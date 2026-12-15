#!/usr/bin/env python3
"""extract_ost_midi.py -- Extract all 94 Sony PS1 pQES tracks from Tales of Destiny (USA) DAT/S.DAT
directly into clean Standard MIDI (.mid) files with accurate tempo, running status, and loop metadata.

Tales of Destiny uses Standard General MIDI program numbers (0..127) and GM drum mapping on channel 10!
"""

from __future__ import annotations

import json
import pathlib
import struct
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "voice_pack" / "src"))
import tod_spec  # noqa: E402


def read_vlq(data: bytes, pos: int, end: int) -> tuple[int, int]:
    val = 0
    while pos < end:
        b = data[pos]
        pos += 1
        val = (val << 7) | (b & 0x7F)
        if not (b & 0x80):
            break
    return val, pos


def write_vlq(val: int) -> bytes:
    if val < 0:
        val = 0
    out = bytearray([val & 0x7F])
    val >>= 7
    while val > 0:
        out.insert(0, (val & 0x7F) | 0x80)
        val >>= 7
    return bytes(out)


def convert_pqes_to_midi(seq_bytes: bytes, track_idx: int) -> tuple[bytes, dict]:
    """Convert a single Sony PS1 pQES v1 buffer into a Standard MIDI Format 0 file."""
    if len(seq_bytes) < 16 or seq_bytes[:4] != b"pQES":
        raise ValueError(f"Track {track_idx}: missing pQES header")

    ver = struct.unpack_from(">I", seq_bytes, 4)[0]
    ppqn = struct.unpack_from(">H", seq_bytes, 8)[0]
    tempo_us = (seq_bytes[10] << 16) | (seq_bytes[11] << 8) | seq_bytes[12]
    rhythm_num = seq_bytes[13]
    rhythm_den = seq_bytes[14]

    if ppqn == 0:
        ppqn = 48
    if tempo_us == 0:
        tempo_us = 500000

    # Emit initial tempo & time signature meta events at tick 0
    track_out = bytearray()
    track_out += b"\x00\xFF\x51\x03" + bytes([(tempo_us >> 16) & 0xFF, (tempo_us >> 8) & 0xFF, tempo_us & 0xFF])
    # Time sig: rhythm_num / (2^rhythm_den)
    if rhythm_num > 0 and rhythm_den < 8:
        track_out += b"\x00\xFF\x58\x04" + bytes([rhythm_num, rhythm_den, 24, 8])

    pos = 15
    end = len(seq_bytes)
    running_status = 0
    cur_tick = 0
    loop_start_tick = None
    loop_end_tick = None
    nrpn_lsb = {}
    nrpn_msb = {}
    programs_used = set()
    note_count = 0
    cur_tempo_us = tempo_us
    total_sec = 0.0
    loop_start_sec = None
    loop_end_sec = None

    while pos < end:
        delta, pos = read_vlq(seq_bytes, pos, end)
        cur_tick += delta
        total_sec += (delta / ppqn) * (cur_tempo_us / 1_000_000.0)
        if pos >= end:
            break

        b = seq_bytes[pos]
        if b & 0x80:
            if b != 0xFF:
                running_status = b
            status = b
            pos += 1
        else:
            status = running_status

        if status == 0xFF:
            if pos >= end:
                break
            meta_type = seq_bytes[pos]
            pos += 1
            if meta_type == 0x2F:
                # PS1 SEQ End-Of-Track is often FF 2F 00 (or just FF 2F)
                if pos < end and seq_bytes[pos] == 0x00:
                    pos += 1
                track_out += write_vlq(delta) + b"\xFF\x2F\x00"
                break
            elif meta_type == 0x51:
                # PS1 SEQ tempo meta is FF 51 t2 t1 t0 (NO length byte 0x03 in PS1 SEQ!)
                if pos + 3 <= end:
                    t_bytes = seq_bytes[pos:pos + 3]
                    # Guard: if first byte is 0x03 and next 3 look like tempo, handle standard SMF too
                    if t_bytes[0] == 0x03 and pos + 4 <= end and ((t_bytes[1] << 16) | (t_bytes[2] << 8) | seq_bytes[pos + 3]) >= 100000:
                        t_bytes = seq_bytes[pos + 1:pos + 4]
                        pos += 4
                    else:
                        pos += 3
                    cur_tempo_us = (t_bytes[0] << 16) | (t_bytes[1] << 8) | t_bytes[2]
                    if cur_tempo_us <= 0:
                        cur_tempo_us = 500000
                    track_out += write_vlq(delta) + b"\xFF\x51\x03" + t_bytes
                continue
            else:
                ln, pos = read_vlq(seq_bytes, pos, end)
                payload = seq_bytes[pos:pos + ln]
                pos += ln
                track_out += write_vlq(delta) + bytes([0xFF, meta_type]) + write_vlq(ln) + payload
                continue

        hi = status & 0xF0
        ch = status & 0x0F

        if hi in (0xC0, 0xD0):
            if pos >= end:
                break
            d1 = seq_bytes[pos]
            pos += 1
            if hi == 0xC0:
                programs_used.add((ch, d1))
                # On channel 9 (percussion), GM standard is program 0 (Standard Drum Kit)
                if ch == 9:
                    d1 = 0
            track_out += write_vlq(delta) + bytes([status, d1])
        elif hi in (0x80, 0x90, 0xA0, 0xB0, 0xE0):
            if pos + 2 > end:
                break
            d1 = seq_bytes[pos]
            d2 = seq_bytes[pos + 1]
            pos += 2

            if hi == 0x90 and d2 > 0:
                note_count += 1

            # PS1 SEQ Loop Markers use NRPN CC 99 (MSB) / CC 98 (LSB) + CC 6 (Data Entry):
            # CC 99 = 20 -> Loop Start, CC 99 = 30 -> Loop End
            if hi == 0xB0:
                if d1 == 99:
                    nrpn_msb[ch] = d2
                    if d2 == 20 and loop_start_tick is None:
                        loop_start_tick = cur_tick
                        loop_start_sec = total_sec
                    elif d2 == 30:
                        loop_end_tick = cur_tick
                        loop_end_sec = total_sec
                elif d1 == 98:
                    nrpn_lsb[ch] = d2

            track_out += write_vlq(delta) + bytes([status, d1, d2])
        else:
            break

    # Ensure track ends with End-of-Track meta event
    if not track_out.endswith(b"\xFF\x2F\x00"):
        track_out += b"\x00\xFF\x2F\x00"

    # Build Standard MIDI Format 0 header + MTrk chunk
    mthd = b"MThd" + struct.pack(">IHHH", 6, 0, 1, ppqn)
    mtrk = b"MTrk" + struct.pack(">I", len(track_out)) + bytes(track_out)

    meta = {
        "track_id": track_idx,
        "version": ver,
        "ppqn": ppqn,
        "initial_bpm": round(60_000_000.0 / tempo_us, 2),
        "duration_sec": round(total_sec, 3),
        "note_count": note_count,
        "loop_start_tick": loop_start_tick,
        "loop_end_tick": loop_end_tick,
        "loop_start_sec": round(loop_start_sec, 3) if loop_start_sec is not None else None,
        "loop_end_sec": round(loop_end_sec, 3) if loop_end_sec is not None else None,
        "programs": sorted(set(p for ch, p in programs_used if ch != 9)),
        "has_drums": any(ch == 9 for ch, _ in programs_used),
    }
    return mthd + mtrk, meta


def fnv1a_64(data: bytes) -> int:
    h = 0xCBF29CE484222325
    for b in data:
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def main() -> None:
    disc_bin = ROOT / "disc" / "Tales of Destiny (USA) (Track 1).bin"
    out_dir = ROOT / "ost_remaster" / "midi"
    out_dir.mkdir(parents=True, exist_ok=True)

    with tod_spec.IsoBinReader(disc_bin) as iso:
        lba, sz = iso.find_file("DAT/S.DAT")
        data = iso.read_range(lba, 0, sz)

    offs = []
    pos = 0
    while True:
        i = data.find(b"pQES", pos)
        if i == -1:
            break
        offs.append(i)
        pos = i + 4

    manifest = []
    seen_hashes = set()
    for idx, start in enumerate(offs):
        end = offs[idx + 1] if idx + 1 < len(offs) else len(data)
        seq_bytes = data[start:end]
        midi_bytes, meta = convert_pqes_to_midi(seq_bytes, idx)
        # Fingerprint first 256 bytes of the raw pQES buffer (exact match in PS1 RAM!)
        fp = fnv1a_64(seq_bytes[:256])
        meta["pqes_hash"] = f"{fp:016x}"
        seen_hashes.add(fp)
        meta["sdat_offset"] = start
        meta["sdat_size"] = end - start
        midi_name = f"track_{idx:02d}.mid"
        meta["midi_file"] = midi_name
        (out_dir / midi_name).write_bytes(midi_bytes)
        manifest.append(meta)

    man_path = ROOT / "ost_remaster" / "ost_manifest.json"
    man_path.write_text(json.dumps({"track_count": len(manifest), "tracks": manifest}, indent=2), encoding="utf-8")

    # Also write ost_index.tsv for build-release/mods/ost_remastered/
    ost_mod_dir = ROOT / "build-release" / "mods" / "ost_remastered"
    ost_mod_dir.mkdir(parents=True, exist_ok=True)
    tsv_lines = ["# pqes_hash_256\ttrack_id\tloop_start_ms\tloop_end_ms\tduration_ms\tfile"]
    for t in manifest:
        ls = int(round((t["loop_start_sec"] or 0.0) * 1000))
        le = int(round((t["loop_end_sec"] or t["duration_sec"]) * 1000))
        dur = int(round(t["duration_sec"] * 1000))
        tsv_lines.append(f"{t['pqes_hash']}\t{t['track_id']}\t{ls}\t{le}\t{dur}\ttrack_{t['track_id']:02d}.wav")
    (ost_mod_dir / "ost_index.tsv").write_text("\n".join(tsv_lines) + "\n", encoding="utf-8")

    looping = sum(1 for t in manifest if t["loop_start_sec"] is not None)
    nonempty = sum(1 for t in manifest if t["note_count"] > 0)
    print(f"Extracted {len(manifest)} MIDI tracks ({nonempty} playable, {looping} with loops, {len(seen_hashes)} unique hashes)")
    print(f"Wrote {ost_mod_dir / 'ost_index.tsv'}")


if __name__ == "__main__":
    main()
