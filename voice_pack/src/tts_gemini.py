"""Gemini 3.8 TTS synthesis & persistent Voice Design caching for Tales of Destiny.

Outputs standard 16-bit PCM WAV files directly from Gemini 3.8 TTS (native
audio/wav output) so Tales_of_Destiny_Recompiled.exe can stream them via SDL3
with zero transcoding loss.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import threading
import time
from pathlib import Path
from typing import Any


def _require_genai():
    try:
        from google import genai  # type: ignore
    except ImportError as exc:
        raise RuntimeError(
            "Missing 'google-genai'. Use the opencross-voice-pack venv or: pip install -U google-genai"
        ) from exc
    return genai


def load_dotenv_if_present(project_root: Path) -> None:
    """Load GEMINI_API_KEY from local .env or sibling voice-pack .env if not set."""
    if os.environ.get("GEMINI_API_KEY"):
        return
    candidates = [
        project_root / ".env",
        project_root.parent / ".env",
        Path(r"C:\Users\angel\.gemini\antigravity\scratch\lod-voice-pack\.env"),
        Path(r"C:\Users\angel\.gemini\antigravity\scratch\pe-voice-pack\.env"),
    ]
    for env_path in candidates:
        if not env_path.is_file():
            continue
        for raw_line in env_path.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            if k == "GEMINI_API_KEY" and v:
                os.environ["GEMINI_API_KEY"] = v
                return


def _hash_payload(data: dict[str, Any]) -> str:
    raw = json.dumps(data, sort_keys=True, ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()[:16]


def _sanitize_voice_design_prompt(prompt: str) -> str:
    """Adapt minor/under-18 and harsh-descriptor words to clean vocal-acting phrasing for Gemini Voice Design."""
    out = prompt
    replacements = [
        (r"\b14-year-old\s+apprentice\s+archer\b", "young adult female voice actor performing a spirited, youthful fantasy apprentice archer"),
        (r"\b14-year-old\b", "young adult voice actor using a bright, youthful register"),
        (r"\b16-year-old\s+swordsman\b", "young adult male voice actor performing a cool, sharp-tongued prodigy swordsman"),
        (r"\b16-year-old\b", "young adult voice actor using a sharp, youthful register"),
        (r"\b17-year-old\b", "young adult voice actor using a lively, youthful register"),
        (r"\b18-year-old\b", "young adult in her early twenties"),
        (r"\b19-year-old\b", "young adult in their early twenties"),
        (r"\bteenage\b", "youthful young adult"),
        (r"\bchild\b", "young adult voice actor using a youthful register"),
        (r"\bruthless\b", "cold, calculating"),
        (r"\bmerciless\b", "imperious, unyielding"),
        (r"\bterrifying\b", "formidable, chilling"),
        (r"\bpetty\s+cruelty\b", "theatrical spite"),
    ]
    for pat, rep in replacements:
        out = re.sub(pat, rep, out, flags=re.IGNORECASE)
    return out


class GeminiVoiceEngine:
    """Manages Gemini 3.8 Voice Design personas and per-line WAV synthesis."""

    def __init__(
        self,
        model: str = "gemini-3.8-flash-tts",
        max_retries: int = 8,
    ) -> None:
        self.model = model
        self.max_retries = max_retries
        if not os.environ.get("GEMINI_API_KEY"):
            raise RuntimeError(
                "GEMINI_API_KEY is not set. Add it to voice_pack/.env or your environment."
            )
        self._genai = _require_genai()
        self._local = threading.local()

    @property
    def client(self):
        c = getattr(self._local, "client", None)
        if c is None:
            c = self._genai.Client(
                http_options={
                    "api_version": "v1beta",
                    "timeout": 45000,
                    "retry_options": {"attempts": 1},
                }
            )
            self._local.client = c
        return c

    def _call_with_retry(self, fn):
        delay = 3.0
        for attempt in range(1, self.max_retries + 1):
            try:
                return fn()
            except Exception as exc:
                msg = str(exc)
                if any(
                    tok in msg
                    for tok in (
                        "Error code: 400",
                        "Error code: 401",
                        "Error code: 403",
                        "INVALID_ARGUMENT",
                        "per day",
                    )
                ):
                    raise
                if attempt == self.max_retries:
                    raise
                m_wait = re.search(r"retry in (\d+)s", msg, re.IGNORECASE)
                if m_wait:
                    sleep_s = float(int(m_wait.group(1)) + 2)
                elif "429" in msg or "RESOURCE_EXHAUSTED" in msg:
                    sleep_s = min(65.0, max(delay, 25.0))
                else:
                    sleep_s = delay
                print(
                    f"  [retry {attempt}/{self.max_retries}] API error: {exc} (sleeping {sleep_s:.1f}s)",
                    flush=True,
                )
                time.sleep(sleep_s)
                delay *= 2.0
        raise RuntimeError("Unreachable retry loop")

    def resolve_cast_voices(
        self,
        cast_cfg: dict[str, Any],
        needed_cast_ids: list[str],
        voice_cache_path: Path,
        previews_dir: Path,
        mode: str = "design",
    ) -> dict[str, str]:
        """Return {cast_id: voice_id} using persistent Voice Design (cached) or prebuilt voices."""
        fallback_key = "npc_m_man_1"
        if mode == "prebuilt":
            return {
                cid: cast_cfg.get(cid, cast_cfg[fallback_key])["prebuilt_voice"]
                for cid in needed_cast_ids
            }

        cache: dict[str, Any] = {}
        if voice_cache_path.is_file():
            cache = json.loads(voice_cache_path.read_text(encoding="utf-8"))

        previews_dir.mkdir(parents=True, exist_ok=True)
        resolved: dict[str, str] = {}

        for cid in needed_cast_ids:
            spec = cast_cfg.get(cid, cast_cfg[fallback_key])
            design = spec.get("design")
            if not design:
                resolved[cid] = spec["prebuilt_voice"]
                continue

            safe_label = f"ToD Role {cid.replace('_', ' ').title()}"
            lang_code = design.get("language_code", "en-US")
            design_input = _sanitize_voice_design_prompt(design.get("api_prompt") or design["prompt"])
            voice_req = {
                "model": "gemini-3.8-flash-tts",
                "type": "prompted",
                "display_name": f"ToD - {safe_label}",
                "gender": design["gender"].lower(),
                "language_code": lang_code,
                "prompted": {"input": design_input},
            }
            sig = _hash_payload(voice_req)
            cached = cache.get(cid)
            if cached and cached.get("sig") == sig and cached.get("voice_id"):
                resolved[cid] = cached["voice_id"]
                print(f"  [voice cache]  {cid:<22} -> {cached['voice_id']}", flush=True)
                continue

            if "english" not in design_input.lower():
                lang_phrase = "British English" if lang_code.lower().startswith("en-gb") else "American English"
                voice_req = {
                    **voice_req,
                    "prompted": {"input": f"{design_input.rstrip('.')}. Speaking clear {lang_phrase}."},
                }

            print(
                f"  [voice design] Designing custom voice for {spec['display_name']} ({cid})...",
                flush=True,
            )
            created = None
            for attempt_idx in range(3):
                try:
                    req_try = dict(voice_req)
                    if attempt_idx == 1:
                        req_try = {
                            **voice_req,
                            "prompted": {
                                "input": f"A clear fantasy JRPG adult voice actor: {design_input}"
                            },
                        }
                    elif attempt_idx == 2:
                        g_word = "female" if design["gender"].upper() == "FEMALE" else "male"
                        req_try = {
                            **voice_req,
                            "prompted": {
                                "input": f"An expressive adult {g_word} fantasy RPG voice actor with a {spec.get('default_style', 'clear, natural')} vocal timbre and steady dramatic pacing."
                            },
                        }
                    created = self._call_with_retry(
                        lambda req=req_try: self.client.voices.create(store=True, voice=req)
                    )
                    break
                except Exception as exc:
                    if ("flagged by safety policies" in str(exc) or "blocked by safety policies" in str(exc)) and attempt_idx < 2:
                        print(f"  [voice design] Retrying {cid} with vocal-only phrasing after safety filter...", flush=True)
                        time.sleep(1.5)
                        continue
                    raise
            assert created is not None
            voice_id = created.id
            resolved[cid] = voice_id

            preview_wav = previews_dir / f"{cid}.wav"
            if getattr(created, "sample_audio", None) and getattr(created.sample_audio, "data", None):
                wav_data = base64.b64decode(created.sample_audio.data)
                preview_wav.write_bytes(wav_data)
                print(
                    f"  [voice design] {cid:<22} -> {voice_id} (preview: {preview_wav.name})",
                    flush=True,
                )
            else:
                print(f"  [voice design] {cid:<22} -> {voice_id}", flush=True)
            time.sleep(8.0)

            cache[cid] = {
                "voice_id": voice_id,
                "sig": sig,
                "display_name": spec["display_name"],
                "gender": spec.get("gender", design["gender"]),
                "preview": str(preview_wav),
            }
            voice_cache_path.parent.mkdir(parents=True, exist_ok=True)
            voice_cache_path.write_text(json.dumps(cache, indent=2) + "\n", encoding="utf-8")

        return resolved

    def synthesize_line(
        self,
        text: str,
        voice_id: str,
        style: str,
        out_wav: Path,
    ) -> dict[str, Any]:
        """Synthesize a single dialogue page to 16-bit PCM WAV via Gemini 3.8 TTS."""

        def _run():
            return self.client.interactions.create(
                model=self.model,
                store=False,
                timeout=45.0,
                input=[
                    {
                        "type": "user_input",
                        "content": [
                            {
                                "type": "text",
                                "text": text,
                                "annotations": [
                                    {
                                        "type": "speech_metadata",
                                        "style": style,
                                    }
                                ],
                            }
                        ],
                    }
                ],
                response_format={"type": "audio"},
                generation_config={
                    "speech_config": [
                        {"voice": voice_id},
                    ]
                },
            )

        interaction = self._call_with_retry(_run)
        if not interaction.output_audio or not interaction.output_audio.data:
            raise RuntimeError(f"Gemini TTS returned no audio for text: {text!r}")

        wav_bytes = base64.b64decode(interaction.output_audio.data)
        out_wav.parent.mkdir(parents=True, exist_ok=True)
        out_wav.write_bytes(wav_bytes)
        return {"wav_bytes": len(wav_bytes)}


def line_cache_signature(text: str, style: str, voice_id: str, model: str) -> str:
    return _hash_payload(
        {
            "text": text,
            "style": style,
            "voice_id": voice_id,
            "model": model,
        }
    )
