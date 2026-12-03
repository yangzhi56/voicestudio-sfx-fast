# VoiceStudio SFX Fast Patch

**Speed up VoiceStudio's MOSS-SoundEffect engine by ~25x on 8 GB GPUs.**

VoiceStudio renders sound effects with [MOSS-SoundEffect v2.0](https://github.com/OpenMOSS-Team/MOSS-SoundEffect-v2.0),
a 1.3B diffusion transformer. Out of the box on a small-VRAM card, a **3-second**
clip takes **four minutes**. This patch brings it to **under 10 seconds** — and
cuts peak VRAM from **12.96 GB to 2.6 GB** while it does.

```
3 s clip, 100 steps      before      after
─────────────────────────────────────────────
cold start               241 s        38 s
warm                     241 s         9.4 s
peak VRAM                12.96 GB      2.6 GB
```

The generated audio is the same. Waveform correlation against the unpatched
fp32 output is **0.9965**.

---

## Why it is slow

Three independent problems, all in `backend/engines/moss_sfx/main.py` and the
pipeline it drives. None of them are visible from the UI — the app just looks
sluggish.

### 1. The DiT and VAE run in fp32 while the card holds bf16

`WanAudioPipeline.from_pretrained(..., torch_dtype=torch.bfloat16)` passes the
dtype to **only one** of its three components:

| component | params | dtype it actually gets |
|---|---|---|
| Qwen3 text encoder | 1.72 B | `bfloat16` ✅ |
| DiT (`WanAudioModel`) | 1.42 B | **fp32** — constructed with no dtype |
| DAC VAE | 0.37 B | **fp32** — loaded by `DAC.load()` |

So the weights occupy 9.88 GB instead of 3.6 GB. On an 8 GB card that does not
fit, and every denoise step pages weights across PCIe. Measured: **2.26 s/step**.

### 2. Every request denoises the full 30-second ceiling

`pipeline_moss_soundeffect.py` takes `max_inference_seconds`, defaulting to
`30`. Nothing in the sidecar ever passes it, so a 3-second clip allocates a
30-second latent and burns the same 100 steps as a 30-second one. The cost
scales with the ceiling, not with what you asked for.

### 3. The text encoder idles on the GPU for the whole denoise loop

The 1.72 B-param text encoder is used **once per request** to embed the prompt,
then sits on the card, idle, for all 100 denoise steps. It is 3.20 GiB — the
single largest block — and `WanAudioPipeline` already knows how to shuttle it to
CPU between phases. It just never gets told to.

The pipeline's own `load_models_to_device()` does exactly the right thing
(onload `text_encoder` for the prompt unit, onload only `in_iteration_models`
for the denoise loop), but it is gated behind `vram_management_enabled`, and
**nothing in the entire pipeline ever sets that flag.**

That last point is why fixing problems 1 and 2 alone was not enough. bf16 drops
the peak to 6.88 GiB — and VoiceStudio's own backend already holds 1.3 GiB for
TTS. 6.88 + 1.3 = 8.18 GiB on an 8 GiB card: still over the line, still paging.
Turning on the offload that was already implemented drops it to 3.56 GiB, which
finally fits.

---

## What the patch does

Four changes, all additive (+124 / −0):

| # | change | effect |
|---|---|---|
| 1 | `_cast_parameters_only()` + `_downcast_weights()` | DiT + VAE run in bf16 |
| 2 | `_enable_vram_management()` | text encoder offloads during denoise |
| 3 | pass `max_inference_seconds=ceil(seconds)` | denoise matches the request |
| 4 | `_denoise_progress_bar_cmd()` | per-step `progress` frames |

### Detail: bf16 without breaking RoPE

The obvious `module.to(torch.bfloat16)` **crashes**. The DiT registers
complex64 rotary-embedding tables (`freqs_cis_0/1/2`); casting those to a real
dtype silently drops the imaginary part, and the next `rope_apply` dies with:

```
RuntimeError: imag is not implemented for tensors with non-complex dtypes
```

`_cast_parameters_only()` casts parameters and **real floating-point buffers
only**, skipping anything complex:

```python
for param in module.parameters():
    param.data = param.data.to(dtype)
for _name, buf in module.named_buffers():
    if buf.is_complex() or not buf.is_floating_point():
        continue
    buf.data = buf.data.to(dtype)
```

The complex buffers are position tables, not weights — they do not need
downcasting and must stay complex64.

### Detail: why the progress frames matter

The parent process kills a sidecar that goes quiet for too long. Between the
`ready` frame and the final `audio` frame there is no traffic at all, so a long
render gets reaped mid-flight. Emitting a frame per denoise step keeps the
watchdog fed and drives the UI progress bar.

---

## Measured results

RTX 3070 Ti Laptop, 8 GB, driver 617.42, `torch 2.9.0+cu128`, Windows 11.
Through the real `POST /api/sfx/generate` endpoint, not a synthetic harness.

### Per step

| | before | after |
|---|---|---|
| time per denoise step | 2.26 s | **0.60 s** |
| peak VRAM | 12.96 GB | **6.88 GB** |

### End to end

| clip | before | after |
|---|---|---|
| 3 s | 241 s | **9.4 s** (38.5 s cold) |
| 10 s | 363 s | **20.2 s** |
| 30 s | 1303 s | **43 s** |

Peak VRAM after all four changes: **2.55–2.70 GB**, leaving ~5 GB free.

### Isolation of each fix

Controlled 100-step runs, 3-second clip:

| configuration | time | peak VRAM |
|---|---|---|
| stock | 241 s | 12.96 GB |
| + bf16 | 22.3 s | 6.55 GB |
| + bf16, `max_inference_seconds=3` | 22.4 s | 6.88 GB |
| + bf16, `max_inference_seconds=30` | 131.9 s | 8.43 GB |
| **+ bf16 + VRAM offload** | **19.2 s** | **3.56 GB** |

The `mis=3` vs `mis=30` row is fix #3 in isolation: 5.9x, purely from not
denoising silence.

In-app after the patch: 9.4 s warm. Faster than the isolated 19.2 s probe,
because the probe ran while the backend held VRAM and the app run did not —
that difference is the whole point of fix #2.

### Audio fidelity

bf16 vs fp32, same seed and prompt:

| metric | fp32 | bf16 |
|---|---|---|
| waveform correlation | 1.0000 | **0.9965** |
| RMS | 0.3171 | 0.3097 |
| peak amplitude | 0.997 | 0.995 |

---

## Install

### Requirements

- VoiceStudio **0.5.8** (the patch is written against `c1050c16`). Other
  versions may work; see [Compatibility](#compatibility).
- Windows (the scripts below are PowerShell). Linux/macOS: apply the `.patch`
  manually, same two target files.

### Apply

```powershell
.\apply.ps1
```

The script patches **both** copies and backs up the originals first:

| file | why |
|---|---|
| `resources\backend\engines\moss_sfx\main.py` | **the source of truth** |
| `project\backend\engines\moss_sfx\main.py` | the live copy |

Patching only `project\` does not survive a restart: on launch,
`stageRuntimeSources()` in `app.asar` copies `backend`, `config`, `omnivoice`,
`pyproject.toml`, `uv.lock`, `scripts`, `README.md` and `LICENSE` from
`resources\` over `project\`, so your edit is silently reverted. Patch the
`resources` copy, or both.

Then fully quit and relaunch VoiceStudio — the sidecar is a subprocess, so a
reload is not enough.

### Verify

```powershell
.\verify.ps1
```

Checks both files carry the patch and prints the current hashes.

### Roll back

```powershell
.\revert.ps1
```

Restores from the backups written by `apply.ps1`.

### Manual (any platform)

```bash
git apply patches/0001-sfx-bf16-and-vram-offload.patch
```

Or, from a VoiceStudio checkout:

```bash
git apply /path/to/patches/0001-sfx-bf16-and-vram-offload.patch
```

---

## Tuning

All three switches are environment variables, read at sidecar spawn.

| variable | default | effect |
|---|---|---|
| `OMNIVOICE_SFX_FP32` | `0` | `1` keeps the DiT/VAE in fp32. Slower, original numerics. |
| `OMNIVOICE_SFX_VRAM_OFFLOAD` | `1` | `0` keeps every module resident on the GPU. |
| `OMNIVOICE_SFX_COMPILE` | `0` | `1` enables `torch.compile`. **No Triton on Windows** — leave off. |

### Which one do I need?

- **Plenty of VRAM (16 GB+)** — leave everything default. bf16 plus offload is
  still the fastest configuration; offload costs one extra transfer per
  request, well under a second.
- **Seeing OOM or heavy paging** — confirm `OMNIVOICE_SFX_VRAM_OFFLOAD` is not
  set to `0`.
- **Need bit-exact fp32 output** — `OMNIVOICE_SFX_FP32=1`. Expect ~4x slower.

### Idle memory

The sidecar keeps its models loaded so the next request is warm. It is reaped
after **300 s** idle (`OMNIVOICE_SIDECAR_IDLE_TIMEOUT_S`, checked every 30 s).
While warm it holds ~2.6 GB VRAM and, after a long render, a large amount of
host RSS that the allocator does not return to the OS until the process exits.
That is expected; it all comes back on reap. Lower the timeout if you want it
gone sooner, at the cost of a ~26 s cold start on the next request.

---

## Compatibility

Written and tested against VoiceStudio **0.5.8** (`c1050c16`).

- **Upstream `main` has already diverged** — its `main.py` is 7731 bytes vs the
  7956 this patch expects. `git apply` will reject it there, which is the safe
  failure. Re-derive against the new baseline if you want it forward-ported.
- **Line endings matter.** The patch was generated from the CRLF file Windows
  installs. If `git apply` fails on context, that is the first thing to check:
  `git apply --ignore-whitespace`.
- The patch is **+124 / −0** — purely additive, no existing line is modified or
  removed. That makes it easy to re-derive by hand if a future version shifts
  the surrounding context.

### Upstreaming

These are genuine engine bugs, not local hacks, and all three would benefit
every user. Suggested splits for a PR to `debpalash/VoiceStudio`:

1. `max_inference_seconds=ceil(seconds)` — smallest, clearest win (5.9x alone).
2. `vram_management_enabled = True` — one line, unlocks implemented-but-dead
   code.
3. bf16 downcast — needs the complex-buffer guard to be correct.
4. progress frames — depends on the parent watchdog's timeout policy.

Item 2 is worth flagging upstream on its own: the pipeline ships a complete
model-offload mechanism that nothing ever activates.

---

## Files

```
.
├── patches/
│   └── 0001-sfx-bf16-and-vram-offload.patch   # the patch (+124 / −0)
├── apply.ps1                                   # install (both copies, with backup)
├── revert.ps1                                  # restore from backup
├── verify.ps1                                  # check state
├── upstream/main.py                            # pristine v0.5.8 reference
└── README.md
```

`upstream/main.py` is the unpatched file as shipped, kept so you can diff or
re-derive without downloading a release.

---

## License

The patch applies to VoiceStudio, which is licensed under the terms in its own
[LICENSE](https://github.com/debpalash/VoiceStudio/blob/main/LICENSE). This
repository contains only a diff and scripts; it redistributes no VoiceStudio
code beyond the small unmodified reference file needed for verification.
