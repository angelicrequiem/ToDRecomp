Tales of Destiny (SLUS-00626) — Starter .psxmod Package
========================================================

This package is a minimal, valid .psxmod archive you can install directly
through the Tales of Destiny Recompiled launcher (Mods -> Install Package).

How to extend this mod for Tales of Destiny:
1. Guarded EXE patches (no C/C++ rebuild required):
   Add [[patch]] entries with target = "main_exe", offset, expected_hex,
   and patch_hex (see psxrecomp/psxmod.md).
2. Disc asset / overlay replacements (no C/C++ rebuild required):
   Add [[overlay]] entries to replace raw or user-data sectors on the disc
   without modifying your original BIN/CUE image.
3. HD Texture Packs:
   Enable the built-in "HD Textures" mod (psx.enhancement.hd-textures) in
   the launcher and place DuckStation-format replacement textures in the
   configured textures folder.
4. Repack after editing:
   python psxrecomp/tools/psxmod_pack.py mods/starter-mod dist/tod-starter-1.0.0.psxmod
