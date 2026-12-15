"""Exact Tales of Destiny (USA, SLUS-00626) M.DAT / M.B script extractor.

Parses ISO9660 Track 1 BIN directly, reads DAT/M.B (1,315 map/event entries),
decompresses Namco compto v1/v3 sub-files inside DAT/M.DAT, splits multi-page
dialogue boxes on 0x0C (form-feed), decodes 0x01 <id> party-member speaker tags,
and emits deterministic FNV-1a 64-bit hashes for runtime matching.
"""

from __future__ import annotations

import hashlib
import re
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import Any

# Standard Tales of Destiny (USA) party member name codes: \x01 <id>
PARTY_TOKEN_MAP: dict[int, str] = {
    0x01: "Stahn",
    0x02: "Rutee",
    0x03: "Leon",
    0x04: "Garr",
    0x05: "Philia",
    0x06: "Mary",
    0x07: "Johnny",
    0x08: "Chelsea",
    0x09: "Bruiser",
    0x0A: "Lilith",
}

DEFAULT_DISC_BIN = (
    Path(__file__).resolve().parents[2]
    / "disc"
    / "Tales of Destiny (USA) (Track 1).bin"
)


def fnv1a_64(text: str) -> str:
    """Return 16-char lowercase hex FNV-1a 64-bit hash of UTF-8 text."""
    h = 0xCBF29CE484222325
    for b in text.encode("utf-8"):
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{h:016x}"


def normalize_for_hash(text: str) -> str:
    """Canonical normalization shared by extractor and C++ runtime."""
    s = text.replace("\r", " ").replace("\n", " ")
    s = re.sub(r"\s+", " ", s).strip()
    # Strip surrounding quotes if present
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        s = s[1:-1].strip()
    return s


def clean_for_tts(text: str) -> str:
    """Clean a dialogue page for expressive Gemini 3.8 TTS synthesis."""
    s = text.replace("\r", " ").replace("\n", " ")
    s = re.sub(r"\s+", " ", s).strip()
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        s = s[1:-1].strip()
    # Collapse repeated spaces around punctuation
    s = re.sub(r"\s+([,.!?])", r"\1", s)
    # Consistent pronunciation of Dymlos ("Dimloss") for TTS without changing hash text
    s = re.sub(r"\bDymlos\b", "Dimloss", s)
    return s


def decode_compto(buf: bytes | memoryview) -> bytes | None:
    """Bit-exact Namco compto v1 / v3 decompressor (from lifebottle/comptoe)."""
    if len(buf) < 9:
        return None
    ver = buf[0]
    if ver not in (1, 3):
        return None
    inl, outl = struct.unpack_from("<II", buf, 1)
    if inl == 0 or outl == 0 or inl > len(buf) - 9 or outl > 4 * 1024 * 1024:
        return None
    F = 0x12 if ver == 1 else 0x11
    T = 2
    N = 0x1000
    text_buf = bytearray(N)
    p = 0
    for n in range(0x100):
        text_buf[p] = text_buf[p + 2] = text_buf[p + 4] = text_buf[p + 6] = n
        text_buf[p + 1] = text_buf[p + 3] = text_buf[p + 5] = text_buf[p + 7] = 0
        p += 8
    for n in range(0x100):
        text_buf[p] = text_buf[p + 2] = text_buf[p + 4] = text_buf[p + 6] = n
        text_buf[p + 1] = text_buf[p + 3] = text_buf[p + 5] = 0xFF
        p += 7
    r = N - F
    src = memoryview(buf)[9 : 9 + inl]
    sp = 0
    out = bytearray()
    flags = 0
    while len(out) < outl and sp < inl:
        flags >>= 1
        if (flags & 0x100) == 0:
            flags = src[sp] | 0xFF00
            sp += 1
        if sp >= inl:
            break
        if flags & 1:
            c = src[sp]
            sp += 1
            out.append(c)
            text_buf[r] = c
            r = (r + 1) & 0xFFF
            continue
        if sp + 1 >= inl:
            break
        i = src[sp]
        j = src[sp + 1]
        sp += 2
        i |= (j & 0xF0) << 4
        j = (j & 0x0F) + T
        if ver == 1 or j < F:
            for k in range(j + 1):
                if len(out) >= outl:
                    break
                c = text_buf[(i + k) & 0xFFF]
                out.append(c)
                text_buf[r] = c
                r = (r + 1) & 0xFFF
        else:
            if i < 0x100:
                if sp >= inl:
                    break
                j = src[sp]
                sp += 1
                i += F + 1
            else:
                j = i & 0xFF
                i = (i >> 8) + T
            for k in range(i + 1):
                if len(out) >= outl:
                    break
                out.append(j)
                text_buf[r] = j
                r = (r + 1) & 0xFFF
    return bytes(out)


class IsoBinReader:
    """Minimal Mode 2/2352 ISO9660 reader for PS1 Track 1 BIN images."""

    def __init__(self, bin_path: Path) -> None:
        self.bin_path = bin_path
        self._fp = bin_path.open("rb")

    def close(self) -> None:
        self._fp.close()

    def __enter__(self) -> "IsoBinReader":
        return self

    def __exit__(self, *exc: Any) -> None:
        self.close()

    def read_sector(self, lba: int) -> bytes:
        self._fp.seek(lba * 2352 + 24)
        return self._fp.read(2048)

    def read_range(self, lba: int, byte_off: int, byte_len: int) -> bytes:
        if byte_len <= 0:
            return b""
        start_sec = lba + (byte_off // 2048)
        off_in_sec = byte_off % 2048
        end_sec = lba + ((byte_off + byte_len - 1) // 2048)
        raw = bytearray()
        for s in range(start_sec, end_sec + 1):
            self._fp.seek(s * 2352 + 24)
            raw.extend(self._fp.read(2048))
        return bytes(raw[off_in_sec : off_in_sec + byte_len])

    def _list_dir(self, lba: int, size: int) -> dict[str, tuple[int, int, int]]:
        data = b"".join(self.read_sector(lba + i) for i in range((size + 2047) // 2048))
        pos = 0
        out: dict[str, tuple[int, int, int]] = {}
        while pos < size:
            rec_len = data[pos]
            if rec_len == 0:
                pos = ((pos // 2048) + 1) * 2048
                continue
            elba = struct.unpack_from("<I", data, pos + 2)[0]
            esize = struct.unpack_from("<I", data, pos + 10)[0]
            flags = data[pos + 25]
            nlen = data[pos + 32]
            name = data[pos + 33 : pos + 33 + nlen].decode("ascii", errors="replace")
            clean_name = name.split(";")[0]
            out[clean_name] = (elba, esize, flags)
            pos += rec_len
        return out

    def find_file(self, rel_path: str) -> tuple[int, int]:
        pvd = self.read_sector(16)
        root_lba = struct.unpack_from("<I", pvd, 156 + 2)[0]
        root_size = struct.unpack_from("<I", pvd, 156 + 10)[0]
        parts = [p.upper() for p in rel_path.strip("/").split("/") if p]
        cur_lba, cur_size = root_lba, root_size
        for idx, part in enumerate(parts):
            entries = self._list_dir(cur_lba, cur_size)
            if part not in entries:
                raise FileNotFoundError(f"ISO9660 entry not found: {rel_path}")
            elba, esize, _ = entries[part]
            if idx == len(parts) - 1:
                return elba, esize
            cur_lba, cur_size = elba, esize
        raise FileNotFoundError(rel_path)


def _decode_tod_bytes(raw: bytes) -> str:
    """Decode Tales of Destiny script bytes, expanding 0x01 <id> party tokens."""
    out: list[str] = []
    i = 0
    n = len(raw)
    while i < n:
        b = raw[i]
        if b == 0x01 and i + 1 < n:
            cid = raw[i + 1]
            name = PARTY_TOKEN_MAP.get(cid)
            if name:
                out.append(name)
                i += 2
                continue
        if b == 0x0A:
            out.append("\n")
        elif 0x20 <= b <= 0x7E:
            out.append(chr(b))
        elif b in (0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0B):
            # Inline formatting/pause/color control codes — skip 1-2 bytes safely
            if b in (0x03, 0x04, 0x05) and i + 1 < n:
                i += 2
                continue
        i += 1
    return "".join(out)


def _parse_dialogue_pages(dec: bytes, map_idx: int, sub_idx: int) -> list[dict[str, Any]]:
    """Extract all speaker+dialogue pages from a decompressed M.DAT script block."""
    # Split on NUL bytes and look for quoted dialogue or speaker\n"..." patterns.
    pages: list[dict[str, Any]] = []
    pos = 0
    page_seq = 0
    for raw_seg in dec.split(b"\x00"):
        seg_off = pos
        pos += len(raw_seg) + 1
        if len(raw_seg) < 6 or b'"' not in raw_seg:
            continue
        # Reject binary garbage: must be mostly printable ASCII / whitespace / control 0x01..0x0C
        good = sum(1 for b in raw_seg if (0x20 <= b <= 0x7E) or b in (0x01, 0x02, 0x03, 0x04, 0x05, 0x0A, 0x0C))
        if good < len(raw_seg) * 0.85:
            continue

        # Split multi-page strings on 0x0C (form feed)
        sub_pages = raw_seg.split(b"\x0c")
        last_speaker = ""
        for sp_idx, sp_bytes in enumerate(sub_pages):
            decoded = _decode_tod_bytes(sp_bytes).strip()
            if not decoded or '"' not in decoded:
                continue

            # Reject binary table noise that happens to include quote bytes
            quote_m = re.search(r'"([^"]+)"', decoded)
            if not quote_m:
                continue
            quoted_inner = quote_m.group(1)
            is_grawlix = bool(re.search(r"[*#$%@]{3,}", quoted_inner))
            if not is_grawlix and not re.search(r"[A-Za-z]{2,}", quoted_inner):
                continue

            speaker = last_speaker
            body = decoded
            # Strip any leading binary table prefix before a valid Speaker\n"..." or ????\n"..." header
            prefix_m = re.search(r"(\?{3,6}|[A-Za-z][A-Za-z0-9 .'\-]{1,26})\n(\".*)", decoded, re.DOTALL)
            if prefix_m:
                cand = prefix_m.group(1).strip()
                if '"' not in cand and not re.search(r"[@#$%^&*{}<>]", cand):
                    speaker = cand
                    body = prefix_m.group(2).strip()
            elif decoded.startswith('"'):
                body = decoded
            else:
                # Only keep if it contains real prose inside quotes
                body = quote_m.group(0)

            tts_text = clean_for_tts(body)
            # Must contain real alphabetic words or intentional grawlix (*#$%@); reject binary-table noise symbols
            words = re.findall(r"[A-Za-z]{2,}", tts_text)
            has_grawlix = bool(re.search(r"[*#$%@]{3,}", tts_text))
            if len(tts_text) < 2 or (not words and not has_grawlix) or re.search(r"[\^{}`<>]", tts_text):
                continue
            if not has_grawlix and re.search(r"[@#$*]", tts_text):
                continue

            last_speaker = speaker
            norm = normalize_for_hash(body)
            text_hash = fnv1a_64(norm)
            speaker_text_hash = fnv1a_64(f"{speaker.lower()}|{norm}") if speaker else text_hash

            pages.append(
                {
                    "id": f"m{map_idx:04d}_s{sub_idx}_p{page_seq:04d}",
                    "map_idx": map_idx,
                    "sub_idx": sub_idx,
                    "offset": seg_off,
                    "page_in_box": sp_idx,
                    "speaker_raw": speaker or "Narrator",
                    "text_raw": body,
                    "text_tts": tts_text,
                    "text_norm": norm,
                    "hash_text": text_hash,
                    "hash_speaker_text": speaker_text_hash,
                }
            )
            page_seq += 1
    return pages


def extract_all_dialogue(
    bin_path: Path = DEFAULT_DISC_BIN,
    max_maps: int | None = None,
) -> list[dict[str, Any]]:
    """Extract dialogue pages across M.DAT entries (deduplicating identical sub-blocks)."""
    all_pages: list[dict[str, Any]] = []
    seen_sub_sha: set[str] = set()

    with IsoBinReader(bin_path) as iso:
        mb_lba, mb_size = iso.find_file("DAT/M.B")
        mdat_lba, _ = iso.find_file("DAT/M.DAT")
        mb = iso.read_range(mb_lba, 0, mb_size)
        entries = [struct.unpack_from("<II", mb, i) for i in range(0, len(mb), 8)]

        limit = len(entries) if max_maps is None else min(len(entries), max_maps)
        for map_idx in range(limit):
            off, sz = entries[map_idx]
            if sz < 16 or sz > 0x200000:
                continue
            chunk = iso.read_range(mdat_lba, off, sz)
            if len(chunk) < 8:
                continue
            n = struct.unpack_from("<I", chunk, 0)[0]
            if n == 0 or n > 64 or 4 + n * 4 > len(chunk):
                continue
            offs = struct.unpack_from(f"<{n}I", chunk, 4)
            for si in range(n):
                so = offs[si]
                se = offs[si + 1] if si + 1 < n else sz
                if so >= sz or se <= so + 9:
                    continue
                sub = chunk[so:se]
                if sub[0] not in (1, 3):
                    continue
                sub_sha = hashlib.sha1(sub).hexdigest()
                if sub_sha in seen_sub_sha:
                    continue
                seen_sub_sha.add(sub_sha)
                dec = decode_compto(sub)
                if not dec or b'"' not in dec:
                    continue
                pages = _parse_dialogue_pages(dec, map_idx, si)
                if pages:
                    all_pages.extend(pages)

    return all_pages


if __name__ == "__main__":
    import collections

    pages = extract_all_dialogue()
    unique_clips = {p["hash_speaker_text"] for p in pages}
    speakers = collections.Counter(p["speaker_raw"] for p in pages)
    print(f"Total dialogue pages: {len(pages)}")
    print(f"Unique (speaker, text) clips: {len(unique_clips)}")
    print(f"Unique speaker headers: {len(speakers)}")
    print("Top 50 speakers:")
    for name, cnt in speakers.most_common(50):
        print(f"  {cnt:5d}  {name}")
