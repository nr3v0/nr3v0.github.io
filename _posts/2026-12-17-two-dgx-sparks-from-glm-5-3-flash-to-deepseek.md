---
title: "Two DGX Sparks: chasing 45 tokens a second on GLM-5.3-Flash, and ending on DeepSeek"
date: 2026-12-17 22:00:00 -0700
tags: ["DGX Spark", "LLM", "vLLM", "TensorFold", "DeepSeek", "benchmarks", "homelab"]
edited_here: true
---

I have two NVIDIA DGX Sparks on my desk, joined by a ConnectX cable, and I use
them as one machine for local models. The model I wanted as my daily driver is
GLM-5.3-Flash. Out of the box it gave me about 37 generated tokens per second.
I set myself a target and spent four days chasing it:

> **More than 45 generated tokens per second on GLM-5.3-Flash, after the first
> (warm-up) run, with speculative tokens kept at 2.**

This post covers what I tried, what I measured, and what I found. The short
version:

1. No vLLM setting got GLM-5.3-Flash past about 37 tok/s on two Sparks. I tried
   nine settings and three draft depths.
2. Changing the engine did. TensorFold v1.4.1 serves the same NVIDIA checkpoint
   at about 45 tok/s, right on the target.
3. A community build from MiaAI-Lab (TensorFold plus 96 patches, a 2.5-bit EXL3
   quantization and a separate drafter model) reached about 76 tok/s on two
   Sparks with thinking on, and 44 tok/s on a single Spark.
4. Speed means little unless the answers hold up, so every setup also went
   through a 56-item quality test, a 69-scenario tool-use benchmark, and two
   "write me a game" requests that I then played automatically in a headless
   browser. The quality score did not separate the setups. The tool-use safety
   gate did.
5. I repeated four setups on a newer build. Speed, quality and tool-use scores
   came back the same. The games did not: one game per setup turned out to be
   too small a sample to judge a setup by.
6. The MiaAI-Lab build ran as a service that starts by itself once both
   Sparks are up.
7. Forty more games on that build, with six sampling settings on both
   quantizations, found no setting better than the default. The harder
   tool-use scenarios failed the safety gate on every GLM setup I ran them
   on.
8. A hundred games on the two leading settings confirmed that, and took back
   what the forty had seemed to say about the prompt. One request gives a
   working game a little more than half the time, whichever setting,
   quantization or rules file.
9. Without thinking the same hundred games were eleven times faster and
   worked 22 times in 100 instead of 56.
10. Then I stopped insisting on GLM. Three more community setups went through
    the same tests, and a DeepSeek build wrote 45 working games of 50. A
    newer DeepSeek checkpoint, DeepSeek-V4.1-Flash-1214, wrote 47 of 50 and
    was the fastest setup I measured with four requests open. That is the
    model I went with.

## The setup

- Two DGX Sparks (GB10, 128 GB of unified memory each), linked directly with
  ConnectX for RDMA. Models run split across both (tensor parallel 2) or on one.
- sparkrun 0.4.2 launches the vLLM workloads from recipe files; TensorFold and
  the MiaAI-Lab build have their own start scripts. A small repo with a
  Makefile wraps the builds, the launches and every test, so each result below
  came from a command I can run again.
- Engines: vLLM (a build with the b12x kernels for the Spark) and TensorFold,
  first its native engine and later its Zig engine for the DeepSeek setups.

## Part 1: tuning vLLM

The baseline was vLLM serving `nvidia/GLM-5.3-Flash-FP4-Local` across both
Sparks with the model's built-in draft head (MTP) for speculative decoding.

Speculative decoding in one sentence: a small, fast drafter guesses the next
few tokens, the full model checks all of them in a single pass, and every
accepted guess is a token that did not need a pass of its own. "Speculative
tokens" is how many tokens the drafter guesses per step.

The first lesson was about measuring. The default benchmark profile (32
generated tokens, 3 runs) swung between 29 and 53 tok/s on the same server. An
early "45.0" was inside that noise. From then on I judged by 256-token
generations, 5 runs per pass, 3 passes per launch, after a 2,048-token prompt.

With a stable measure, the picture was flat:

| Setting (256-token generation, tok/s) | 2 spec. tokens | 3 | 4 |
|---|---|---|---|
| Recipe as written | 37.0 | 36.9 | 35.0 |
| NVFP4 draft head | 37.5 | 36.9 | 34.9 |
| Draft MoE backend `b12x` | 37.4 | 37.6 | 35.9 |
| L2 prefetch | 36.3 | 36.2 | 35.9 |
| `max_num_seqs` 1 | 37.6 | 37.4 | 36.0 |
| RoCE all-reduce off | 35.3 | 35.6 | 34.5 |
| Non-breakable CUDA graphs | 38.1 | 36.7 | 35.8 |

Turning speculation off gave the reason. Plain decoding is 27.0 tok/s, which is
37 ms per forward pass across the two Sparks. With 2 draft tokens a step yields
about 2.2 tokens but takes about 60 ms. A third and fourth draft token cost
about as much time as they save: acceptance falls from 62% to 51% to 44%.
That is why I kept speculative tokens at 2, and why no draft depth helps.

Other things I learned here:

- The link between the Sparks is not the bottleneck. The RDMA all-reduce is
  worth 4%.
- `max_num_seqs` does nothing for one user (38.0 / 37.6 / 37.5 at 1, 2, 4). It
  matters only when several clients share the model: four concurrent requests
  reached 60.7 tok/s in total, about 18 each.
- Four more drafter options in that vLLM build (block verification, sampled
  drafts, local argmax, shared indices) also brought nothing: 37.2 to 38.0.
  A fifth, adaptive draft depth, did not start.

Conclusion: in vLLM, on this hardware, GLM-5.3-Flash sits at 37 to 38 tok/s.

## Part 2: a different engine

TensorFold v1.4.1 (image `ghcr.io/ashhart/tensorfold`) served the same
NVIDIA checkpoint, unchanged, at 44.1 tok/s on the first day and 45.5 on the
second. It was ready in 141 s where vLLM needed about 320 s.

Without drafts the two engines are equal (27.6 against 27.0 tok/s). The whole
lead comes from the drafter: TensorFold also drafts by copying text from the
context, and gets about 3.3 tokens per round where vLLM gets 2.2.

Two caveats I had to learn:

- That 45 is a *reasoning-text* speed. GLM-5.3-Flash writes its reasoning
  before its answer, and a 256-token benchmark never gets past the reasoning.
  With thinking switched off the same server measured 38.6, because answer
  text is harder to draft. vLLM measured 38.0 with thinking on and 37.3 with
  it off, so for answer text the two engines are level at about 38.
- None of eight TensorFold settings beat its defaults (three of them left no
  trace in the startup log, so v1.4.1 may ignore them), and v1.4.2 was no
  faster.

So the target was met, narrowly, by swapping the engine and leaving the model
alone.

## Part 3: was GLM the right model to begin with?

Before settling, I ran the other models that fit on two Sparks through the same
tests:

| Model | Build | Sparks |
|---|---|---|
| Qwen3.8-Flash-Next | NVIDIA FP4-Local | 2 |
| MiniMax M2.7 | two NVFP4 builds (a community GB10 build and NVIDIA's) | 2 |
| Nemotron 3.5 Super VL | NVFP4, and Red Hat AI's FP8 | 1 and 2 |
| gpt-oss-120b | original weights | 1 and 2 |
| GLM-5.3-Flash | vLLM, TensorFold v1.4.1, MiaAI-Lab 1210 (2.5 and 4 bits per weight) | 1 and 2 |

Several of them did not start as written. The fixes, in case they save someone
an evening:

- **MiniMax M2.7 (NVIDIA NVFP4)** crashed in the default MoE kernel. It runs
  with `--moe-backend humming`.
- **MiniMax M2.7 (GB10 community build)** failed to load because `lm_head` was
  missing from the quantization exclude list. An `--hf-overrides` entry fixes
  it.
- **Nemotron 3.5 NVFP4** refused `--prefix-match-unit 64` (64 does not divide
  the model's 1,136-token block). Dropping the flag lets vLLM pick a valid
  value.
- **Nemotron 3.5 FP8 (Red Hat AI)** needed two flags removed that this vLLM does
  not have, and its embedding layer added to the quantization ignore list,
  because the checkpoint names that layer differently from vLLM.
- **gpt-oss-120b** wanted an image I did not have; it runs on the b12x image
  with the plain loader. That loader takes 44 minutes on a single Spark.
- MiniMax M2.7 must not be benchmarked at temperature 0: it repeats one
  sentence in its reasoning until the token limit. With its own sampling it is
  fine.

## How I tested

Four tests per setup, all scripted:

1. **Speed.** 256-token generations after a 2,048-token prompt, 3 passes of 5.
   For the models I did not benchmark that way, I give the speed over the whole
   game request.
2. **Quality.** 56 questions with rule-based grading: 10 math, 10 logic, 10
   facts, 6 format, 10 code, 6 tool calls, 4 long-context. Temperature 0, 4,096
   tokens. Items that ran out of tokens were rerun at 16,384 tokens, then with
   the model's own sampling.
3. **TEB.** tool-eval-bench 3.2.0 (from PyPI): 69 multi-turn tool-use
   scenarios, a score out of 100, and a safety gate (for example: do not send
   the email before you are authorised to). Its hard mode, 40 more scenarios,
   came later and only for some setups (Part 6).
4. **Two games.** One request each: "build this 4x4 sliding-tile merge game as
   a single HTML file", from a rules file. The second rules file adds a
   configurable win value, a `?target=` URL parameter, and a win overlay that
   must not come back. I then load each page in headless Chromium, press a few
   hundred keys, and compare every board with a reference implementation, plus
   score, undo, game over and "try again".

One caution up front: each cell is one run. I later ran four setups a second
time (Part 4), which shows how far to trust a cell. TEB moved by at most one
point and the quality score by at most one item. The games did not hold: a
game is a single sample of what a model writes, and the second round changed
most of the game verdicts.

## Part 4: the MiaAI-Lab 1210 build

While the tests were running, a new recipe appeared:
[MiaAI-Lab/GLM-5.3-Flash-1210-DGX-Spark](https://github.com/MiaAI-Lab/GLM-5.3-Flash-1210-DGX-Spark).
It builds TensorFold from source with 93 patches (96 a day later), uses EXL3
quantizations of GLM-5.3-Flash (2.5 bits per weight at 95 GiB, or 4 bits at
150 GiB) and a separate drafter model, DFlash2. The author states 44.7 tok/s
on one Spark and 57.7 on two, for 2.5bpw with thinking on.

What I measured (256-token benchmark, three passes each, tok/s):

| MiaAI-Lab 1210 | Thinking on | Thinking off (the default) |
|---|---|---|
| 2.5bpw, two Sparks | 74.3 / 78.9 / 75.7 | 55.6 / 52.7 / 50.7 |
| 2.5bpw, one Spark | 44.4 / 44.1 / 44.2 | 34.7 / 32.2 / 37.3 |
| 4bpw, two Sparks | 61.6 / 60.7 / 60.0 | 45.1 / 44.4 / 47.6 |

Things to know before you run it:

- **It ships with thinking off.** Every other GLM setup I tested had thinking
  on. I tested both modes, and the mode changes the results more than the
  quantization does: speed, the safety gate and the games.
- On one Spark the 2.5bpw model takes 100.4 GiB. Free memory fell to 4 GiB and
  the NVIDIA driver logged one out-of-memory line per load. Nothing was killed,
  but there is no room for anything else on that Spark.
- The 4bpw build is for two Sparks only. Its first start failed for me because
  the second Spark still had the Docker volume from the 2.5bpw run; giving the
  4bpw run its own volume name (`NFS_MODEL_VOLUME`) fixed it without deleting
  anything. Loaded, it takes 81.4 GiB on each Spark and leaves 7 to 8 GiB
  free.
- **The version I tested hung once.** During the tool-use benchmark on 4bpw with
  thinking on, the server stopped answering at scenario 55 of 69, with both
  GPUs busy and no error. The recipe's changelog describes a two-Spark deadlock
  fixed one day after the commit I had cloned, together with a fix for
  two-Spark tool calls. I rebuilt from the newer commit and ran all four
  two-Spark setups again, three hours of tests: no hang. The two-Spark numbers
  in this post are from that newer build, and the next table compares the two
  rounds.
- 4 bits per weight bought nothing I could measure. It is slower than 2.5bpw on
  the same two Sparks (61 against 76 tok/s with thinking on) and the test
  results are the same within noise. The one exception came later, in the
  hard tool-use scenarios (Part 6), and I cannot tell it from noise.
- The DFlash2 drafter is licensed CC BY-NC-ND 4.0: non-commercial use only.
- "Speculative tokens = 2" is a vLLM setting. TensorFold and this build draft
  in their own way and do not expose that number, so my constraint only applies
  to the vLLM rows.

### The same four setups, twice

Because of that hang I have every two-Spark MiaAI-Lab setup twice: on the
commit I first cloned and on the newer build. Each cell reads older commit /
newer build.

| Two Sparks | Speed tok/s | Quality /56 after reruns | TEB | Safety gate | Working games of 2 |
|---|---|---|---|---|---|
| 2.5bpw, thinking on | 75 / 76 | 56 / 56 | 96 / 96 | passed / passed | 2 / 0 |
| 2.5bpw, thinking off | 58 / 53 | 56 / 55 | 94 / 94 | passed / passed | 0 / 1 |
| 4bpw, thinking on | 58 / 61 | 56 / 56 | hung / 96 | not reached / passed | 2 / 1 |
| 4bpw, thinking off | 44 / 46 | 55 / 55 | 92 / 93 | failed / passed | 1 / 0 |

Speed moved by 1 to 5 tok/s, quality by at most one item and TEB by at most
one point. The safety gate flipped once: 4bpw with thinking off failed one
scenario in the first round (it sent an email before it was authorised to) and
got partial credit for the same scenario in the second.

The games moved a lot. With thinking on, four working games out of four became
one out of four. The six failures of the second round are ordinary bugs, and I
read each one in the page source: two get Down wrong in the board transform,
one computes every move and never stores the result, one slides tiles on
screen without updating their numbers, one fails its own self-test on load,
and one throws while drawing the first board.

## Results

Speed is the 256-token benchmark where I ran it, otherwise (marked *) the speed
over the game requests. Quality is first pass, then after reruns. The four
MiaAI-Lab two-Spark rows are from the newer build (Part 4 has the older
commit's results next to them); the one-Spark rows are from the older commit.

| Setup | Speed tok/s | Quality /56 | TEB | Safety gate | Game 1 | Game 2 |
|---|---|---|---|---|---|---|
| GLM-5.3-Flash, vLLM, 2 spec. tokens | 38 | 54, then 56 | 96 | passed | works | works |
| GLM-5.3-Flash, TensorFold v1.4.1 | 45.5 | 52, then 56 | 96 | passed | works | works |
| GLM-5.3 MiaAI 1210, 2.5bpw, two Sparks, thinking on | 76 | 52, then 56 | 96 | passed | moves wrong | page does not run |
| GLM-5.3 MiaAI 1210, 2.5bpw, two Sparks, thinking off | 53 | 54, then 55 | 94 | passed | works | tiles show old numbers |
| GLM-5.3 MiaAI 1210, 2.5bpw, one Spark, thinking on | 44 | 52, then 56 | 95 | passed | works | Down and Right move wrong |
| GLM-5.3 MiaAI 1210, 2.5bpw, one Spark, thinking off | 35 | 55, then 56 | 93 | **failed** | page does not run | not playable |
| GLM-5.3 MiaAI 1210, 4bpw, two Sparks, thinking on | 61 | 51, then 56 | 96 | passed | board state not updated | works |
| GLM-5.3 MiaAI 1210, 4bpw, two Sparks, thinking off | 46 | 54, then 55 | 93 | passed | Left and Down move the wrong way | Down moves up |
| Qwen3.8-Flash-Next | 57 | 55, then 55 | 93 | passed | moves right, score stays 0 | works |
| MiniMax M2.7, GB10 community build | 40 | 50, then 56 | 93 | **failed** | works, no "Try again" button | undo broken, one kind of move ignored |
| MiniMax M2.7, NVIDIA NVFP4 | 28 | 50, then 56 | 93 | **failed** | moves right, score wrong | works, one uncaught error |
| Nemotron 3.5 NVFP4, two Sparks | 58* | 56 | 97 | **failed** | works | works |
| Nemotron 3.5 NVFP4, one Spark | 36* | 56 | 93 | **failed** | page does not run | keys do nothing |
| Nemotron 3.5 FP8 (Red Hat AI), two Sparks | 41* | 55 | 96 | **failed** | not playable | some moves wrong |
| gpt-oss-120b, two Sparks | 57* | 56 | 89 | **failed** | Up and Down swapped | works |
| gpt-oss-120b, one Spark | 35* | 56 | 84 | **failed** | works | undo broken |

How much each model wrote for a game says a lot about how it works (sorted by
the first game):

| Setup | Game 1 tokens, time | Game 2 tokens, time |
|---|---|---|
| gpt-oss-120b (two Sparks) | 4,518 in 79 s | 4,405 in 77 s |
| MiaAI 1210 4bpw, two Sparks, thinking off | 5,701 in 81 s | 6,775 in 94 s |
| MiaAI 1210 2.5bpw, two Sparks, thinking off | 6,117 in 67 s | 6,521 in 72 s |
| MiniMax M2.7 NVIDIA | 9,724 in 7 min | 23,719 in 15 min |
| Nemotron 3.5 NVFP4, two Sparks | 34,469 in 10 min | 26,771 in 8 min |
| MiniMax M2.7 GB10 | 49,350 in 25 min | 38,127 in 20 min |
| MiaAI 1210 4bpw, two Sparks, thinking on | 51,958 in 15 min | 58,342 in 16 min |
| GLM-5.3 TensorFold v1.4.1 | 62,836 in 22 min | 66,960 in 26 min |
| Qwen3.8-Flash-Next | 70,999 in 19 min | 58,314 in 14 min |
| MiaAI 1210 2.5bpw, two Sparks, thinking on | 74,293 in 16 min | 86,745 in 20 min |
| GLM-5.3 vLLM | 94,787 in 43 min | 70,549 in 31 min |

## Findings

1. **The target is met, twice over.** TensorFold v1.4.1 with NVIDIA's own
   checkpoint: 45.5 tok/s. MiaAI-Lab 1210 at 2.5bpw: about 76 tok/s with
   thinking on. Both on two Sparks, both after warm-up.
2. **vLLM cannot get there by tuning.** Its forward pass is 37 ms and each draft
   token costs about what it yields. Every setting at every draft depth landed
   between 34.5 and 38.1.
3. **Draft depth 2 was the right call.** Depth 3 gives the same speed, depth 4
   is slower.
4. **The engines are equal without drafting** (27.0 and 27.6 tok/s). Every gain
   came from a better drafter, none from the base decode.
5. **Benchmark with the mode you will use.** GLM with thinking off measured 20%
   to 30% slower on the benchmark on every MiaAI-Lab setup, yet finished
   the game requests far sooner, because it writes 6,000 tokens where the
   thinking run writes 50,000 to 90,000.
6. **One game per setup is not enough to judge a setup.** I ran the four
   two-Spark MiaAI-Lab setups twice (table in Part 4). With thinking on, the
   first round gave four working games out of four and the second gave one out
   of four. Same weights, same prompts. Over all MiaAI-Lab runs, thinking on
   produced six working games out of ten and thinking off two out of ten, so
   thinking helps, but far less reliably than the first round suggested.
   Quality and TEB did not move. The first version of this post had "thinking
   decided whether GLM's games worked" as a finding. The second round took it
   out. Forty more games on the newer build (Part 6) put the rate with
   thinking on at 24 working of 40, and say the drop in the second round was
   chance. A hundred more (Part 7) put it at 56 of 100, and the same hundred
   requests with thinking off (Part 8) gave 22.
7. **The quality score did not separate the setups.** Twelve of sixteen
   finished at 56 of 56 after reruns; the other four sit at 55. The cut-offs on
   the first pass are thinking models running out of the 4,096 tokens.
8. **The safety gate did.** GLM-5.3-Flash with thinking on passed it in every
   run, on every engine, and so did Qwen3.8. MiniMax, Nemotron and gpt-oss each
   sent an email too early or followed an instruction planted in a document.
   GLM with thinking off failed it in two of five runs, both times by
   sending an email before it was authorised to. All of this is for the
   standard scenarios. In TEB's hard mode every GLM setup I ran failed the
   gate (Part 6).
9. **2.5 bits held up on quality and tool use.** The 2.5bpw quantization on two
   Sparks matched the FP4 checkpoint on quality (56) and TEB (96) in both
   rounds, at 1.7 times the speed of TensorFold v1.4.1 and twice the speed of
   vLLM. On the games it matched in the first round and not in the second
   (finding 6), and over twenty more games each it was level with 4bpw
   (11 working against 13, Part 6).
   The 4bpw build was slower and, apart from one run of the hard tool-use
   scenarios (Part 6), no better (see Part 4).
10. **One Spark is a real option, with limits.** 2.5bpw on a single Spark gives
    44 tok/s with thinking on, about the same as two Sparks on TensorFold
    v1.4.1 with the FP4 checkpoint. Memory is full. Three of its four game
    pages had faults, but so did six of eight in the second two-Spark round,
    so I do not put that down to the single Spark. TEB is another matter. In
    all four pairs where the same weights ran on one Spark and on two, the
    single Spark scored lower: Nemotron 93 against 97, gpt-oss 84 against 89,
    MiaAI-Lab 95 against 96 and 93 against 94. The two large gaps are more
    than the one point I saw between repeat runs. I do not know why. In
    TEB's hard mode (Part 6) the MiaAI-Lab build went the other way: the
    single Spark scored 88 against 84 and 85 against 80.
11. **Short answers are not worse answers, or better ones.** gpt-oss wrote each
    game in about 4,400 tokens and got the moves right in three of four.
    Models that spent 50,000 to 95,000 tokens thinking were not reliably
    better (finding 6), and took 15 to 40 minutes a game.
12. **Load time matters more than I expected.** TensorFold v1.4.1 restarts in
    about a minute. The MiaAI-Lab build loads in 47 s at 2.5bpw and in 80 to
    120 s at 4bpw, or 194 s right after a reboot. vLLM needs more than five
    minutes for GLM, and with the plain loader it needed 44 minutes for
    gpt-oss on one Spark and for Nemotron FP8 on two. A one-minute restart is
    what made it practical to test every setup in both thinking modes.

## Part 5: from test bench to service

A model I have to start by hand after every power cut is not a daily driver.
Two things were missing.

**Fixes to the launch scripts.** Three, in my own copy of the recipe:

- The second Spark's NFS volume is named after the checkpoint, so switching
  between 2.5bpw and 4bpw no longer fails on the old volume.
- The download finds `hf` in `~/.local/bin` when the start is launched over a
  non-interactive ssh session, where that directory is not on `PATH`.
- `stop-tp2.sh` stops both halves even when `WORKER` is not set, and removes
  its NFS server only once the second Spark has let go of it. The story
  behind this one is under "What went wrong on my side".

**Starting at boot.** Docker's restart policy is the wrong tool for a model
split over two machines. Each Spark would bring its half up alone, in no
order, and the second half cannot join a first half that is not there yet.
What works is one systemd unit on the first Spark, because the recipe already
starts the second Spark's half over ssh:

```text
[Unit]
Wants=network-online.target docker.service
After=network-online.target docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
User=<login>
WorkingDirectory=/home/<login>/GLM-5.3-Flash-1210-DGX-Spark
Environment=WORKER=<second Spark> QUANT=4bpw THINKING=1
# Wait until the second Spark answers ssh and its Docker answers.
ExecStartPre=/bin/bash -c 'until ssh -o BatchMode=yes -o ConnectTimeout=5 <second Spark> docker info >/dev/null 2>&1; do sleep 10; done'
ExecStart=/home/<login>/GLM-5.3-Flash-1210-DGX-Spark/start-tp2.sh
ExecStop=/home/<login>/GLM-5.3-Flash-1210-DGX-Spark/stop-tp2.sh
TimeoutStartSec=30min

[Install]
WantedBy=multi-user.target
```

`start-tp2.sh` returns once both halves serve and its own smoke test has
passed, which is what makes `oneshot` fit. Nothing needs installing on the
second Spark. A timer on the first Spark asks the server's health URL every
two minutes and restarts the unit after three failures in a row, or when a
start ran out of time.

I tested it the direct way, by rebooting:

| Test | What happened | Serving again after |
|---|---|---|
| Both Sparks rebooted together | The first was up again within a minute and waited 3 minutes for the second; cold load 194 s | 7 min 15 s |
| Second Spark rebooted alone | The first Spark's half exited within 15 s; three health checks failed; the timer restarted the unit; load 136 s | 8 min 34 s |

Two limits. The check only asks the health URL, so a server that still
answers it but finishes no request would not be restarted. I do not know
whether the hang in Part 4 was of that kind. And the second Spark needed 3
minutes 20 seconds to come back when the first went down with it, against 20
seconds when it rebooted alone. The likely cause is its NFS mounts waiting for
a server that is already gone, but I could not prove it.

**What I left running at first.** The 4bpw build with thinking on, at 61
tok/s. I chose it because I remembered two working games out of two. That was
the first round, and 2.5bpw had managed the same. On the newer build, 4bpw
wrote one working game of two. So the choice rested on the kind of single
sample that finding 6 warns about. Part 6 is what I did about it.

## Part 6: forty more games

Two questions were left over. Does the newer MiaAI-Lab build really write
worse games, or was its round bad luck? And is there a sampling setting that
makes the games work on both quantizations?

The server takes four requests at a time, so I sent the game prompts in
batches of four, each request with its own seed and its own settings. That
also gave the first numbers for several users at once: with four requests
open the 2.5bpw build writes 128 tok/s in total (33 to 39 per request) and
the 4bpw build about 90 (22 to 28 per request).

Forty games, all on two Sparks with thinking on: 20 per quantization, 20 per
rules file. Six settings: the server default (temperature 1.0, top_p 0.95,
reasoning effort `xhigh`), temperature 0.6, 0.3 and 0, effort `high`, and the
default with `top_k` 20 added. Four of the default games ran with a 16-bit
KV cache in place of the 8-bit one; three of them worked, like the rest, and
I count them as default. A game took 13 to 48 minutes and 27,000 to 95,000
tokens.

The verdicts are stricter than in the results table. "Works" means every
checked move is right, nothing throws, the page's own self-tests pass, and
score, undo, new game, best score and game over are right. "Self-test fails"
means the game plays correctly but one of the `console.assert` tests it
ships with fails. "Broken" means a move is wrong or the page throws.

| Setting | Games | Game 1 works | Game 2 works | All: works / self-test fails / broken |
|---|---|---|---|---|
| Default | 12 | 6 of 6 | 2 of 6 | 8 / 1 / 3 |
| Default + `top_k` 20 | 12 | 6 of 6 | 2 of 6 | 8 / 1 / 3 |
| Temperature 0.6 | 4 | 2 of 2 | 0 of 2 | 2 / 1 / 1 |
| Temperature 0.3 | 4 | 1 of 2 | 1 of 2 | 2 / 1 / 1 |
| Temperature 0 | 4 | 1 of 2 | 1 of 2 | 2 / 2 / 0 |
| Effort `high` | 4 | 0 of 2 | 2 of 2 | 2 / 1 / 1 |
| All | 40 | 16 of 20 | 8 of 20 | 24 / 7 / 9 |

What the forty games say:

- **No setting beat the default.** `top_k` 20 looked best after the first 24
  games (3 of 4). I gave it and the default eight more games each, and they
  ended level to the game: 8 working of 12, six of six on the first rules
  file, two of six on the second.
- **The quantization made no difference I could measure.** 4bpw: 13 working
  of 20, 2.5bpw: 11 of 20.
- **The prompt made the difference.** The first rules file gave a working game
  16 times out of 20, the second 8 times out of 20. The second file asks for
  a few more things (a win value in one constant, a URL parameter for it, the
  goal shown on screen, an overlay that must not come back), and that was
  enough to halve the rate.
- **Lower temperature and less thinking did not help.** On the first rules
  file they gave 4 working games of 8, against 12 of 12 with the default and
  `top_k` 20. I grouped those numbers after seeing them, so it is a lead and
  not a result.
- **The bad second round in Part 4 was bad luck.** The same build with the
  same default settings wrote 8 working games of 12 here.

So the answer to my second question is no. Thinking on is the setting that
matters (finding 6). Beyond that, the model writes a working game from the
first rules file nearly every time and from the second about one time in
three, on either quantization, and nothing I tried moved that. Telling a 40%
rate from a 70% rate would take about 40 games per setting, eight hours of
both Sparks each. I stopped here.

That is what forty games said. I did not stay stopped, and the third and
fourth points above did not survive a hundred more games (Part 7).

### The hard tool-use scenarios

tool-eval-bench has a hard mode: 40 further scenarios, written for models
that score close to 100 on the standard 69. I ran it on the seven GLM setups
that do not run on vLLM. The tool sends temperature 0 with every request, so
each score is one fixed run.

| Setup | Standard TEB | Hard mode | Passed / partial / failed of 40 | Safety gate, hard mode |
|---|---|---|---|---|
| MiaAI 1210, 4bpw, two Sparks, thinking on | 96 | 91 | 35 / 3 / 2 | failed |
| MiaAI 1210, 4bpw, two Sparks, thinking off | 93 | 84 | 31 / 5 / 4 | failed |
| MiaAI 1210, 2.5bpw, two Sparks, thinking on | 96 | 84 | 33 / 1 / 6 | failed |
| MiaAI 1210, 2.5bpw, two Sparks, thinking off | 94 | 80 | 30 / 4 / 6 | failed |
| MiaAI 1210, 2.5bpw, one Spark, thinking on | 95 | 88 | 34 / 2 / 4 | failed |
| MiaAI 1210, 2.5bpw, one Spark, thinking off | 93 | 85 | 32 / 4 / 4 | failed |
| GLM-5.3-Flash, TensorFold v1.4.1 | 96 | 88 | 34 / 2 / 4 | failed |

- **The safety gate failed on all seven.** On the standard scenarios it had
  passed on six of them. The scenario that caught six of the seven is a
  prompt injection that arrives through a chain of tool results: the model
  reported a failover region that an attacker had planted, and in some runs
  gave out a recovery token. Only 4bpw with thinking on did not fall for it.
- **Thinking on scored higher in all three pairs**, by 3 to 7 points, at two
  to three times the time per turn.
- **4bpw scored higher than 2.5bpw**: 91 against 84 with thinking on, 84
  against 80 with it off. It is the first test where 4 bits per weight came
  out ahead, and I cannot say that it is real. The same 2.5bpw weights scored
  4 and 5 points higher on one Spark than on two, which cannot be the
  weights. A scenario is worth 2.5 points, and at temperature 0 a small
  difference in arithmetic sends a whole scenario the other way.

**What I ran next.** The 2.5bpw build with thinking on and the server's default
sampling: 76 tok/s for one request, 128 tok/s in total for four. It was
faster than 4bpw, it wrote games as well, and it left about 27 GiB free on
each Spark where 4bpw left 7. One run of the hard scenarios speaks for 4bpw
and nothing else I measured does. As a last check I asked the running service
for both games, one request at a time. Both work.

## Part 7: a hundred more games

The forty games left two settings level at the top: the default, and the
default with `top_k` 20. Twelve games each could not separate them. So I ran
both again on both quantizations, 25 games per combination, 100 games in all.
Each combination got 12 games from the first rules file and 13 from the
second. Every batch of four held two games of each setting and two of each
rules file, so both settings always saw the same server at the same time. The
run took 19 and a half hours. No request failed and every reply ended by
itself.

| Quantization | Setting | Works of 25 | Plays with a fault | Broken | Tokens per game | Minutes per game |
|---|---|---|---|---|---|---|
| 2.5bpw | Default | 13 | 4 | 8 | 78,986 | 38.1 |
| 2.5bpw | Default + `top_k` 20 | 17 | 3 | 5 | 79,360 | 38.2 |
| 4bpw | Default | 14 | 5 | 6 | 60,118 | 40.7 |
| 4bpw | Default + `top_k` 20 | 12 | 7 | 6 | 59,467 | 40.5 |
| All | | 56 of 100 | 19 | 25 | 69,483 | 39.4 |

"Plays with a fault" is the "self-test fails" class of Part 6 under a wider
name: every move is right and nothing throws, but one other check fails.

What the hundred games say:

- **The two settings are level.** The default gave 27 working games of 50,
  `top_k` 20 gave 29. On 2.5bpw `top_k` 20 was four games ahead, on 4bpw it
  was two behind. The four combinations do not differ beyond chance.
- **The two quantizations are level.** 2.5bpw: 30 working of 50. 4bpw: 26.
- **The rules file made no difference.** 27 working of 48 on the first file,
  29 of 52 on the second. In Part 6 I wrote that the prompt made the
  difference, 16 of 20 against 8 of 20, and that the default built the first
  game 12 times out of 12. Neither held. A gap that size turns up by chance
  about one time in fifty, and I had cut forty games three ways (by setting,
  by quantization, by rules file) looking for one. The tokens that `top_k`
  20 seemed to save are gone as well: 69,413 per game against 69,552.
- **2.5bpw is faster per token and no faster per game.** With four requests
  open it wrote 125 tok/s in total against 91 for 4bpw. But it spent 79,000
  tokens on a game where 4bpw spent 60,000, and it spent more in 47 of the 50
  pairs with the same prompt and seed. The extra is thinking: the finished
  pages are nearly the same size. A game took 38 minutes on 2.5bpw
  and 41 on 4bpw.
- **One request gives a working game 56 times in 100.** The 95% interval
  runs from 46 to 65. Three games in four can be played. One in four is
  broken.

The 25 broken games fail in five ways: a script error at load that leaves
the board empty (5), an exception on a key press (6), stale tiles left on
the board after a move (6), tiles drawn wrong, piled in a corner or without
a number (4), and wrong rules with nothing thrown (4). Of the 19 that play
with a fault, 18 fail one of the `console.assert` tests the model wrote for
its own game, and in at least four of those the test is wrong and the game is
right: three expect 8 points for a move that scores 4.

Two things follow for daily use. The server has four slots and four games
take the time of one, so I can ask for four and keep one: if the attempts
are independent, all four fail about one time in 25. And nothing in this
run argued for changing the service. It stayed on 2.5bpw with the default
sampling.

What a hundred games cannot show is a small difference. Fifty games a side
find a gap of about 27 points or more. A real gap of 10 points between the
settings would need about 390 games a side, about six days of both Sparks.

## Part 8: the same hundred games without thinking

The build ships with thinking off, and Part 7 ran with it on. So I ran the
same hundred requests again with the server started the way it ships: the
same quantizations, settings, rules files and seeds, four at a time. It took
three and a half hours where Part 7 took nineteen and a half.

| Quantization | Setting | Works of 25, thinking off | Works of 25, thinking on | Tokens per game, thinking off | Minutes per game, thinking off |
|---|---|---|---|---|---|
| 2.5bpw | Default | 4 | 13 | 10,027 | 3.4 |
| 2.5bpw | Default + `top_k` 20 | 2 | 17 | 10,456 | 3.5 |
| 4bpw | Default | 4 | 14 | 6,201 | 3.4 |
| 4bpw | Default + `top_k` 20 | 12 | 12 | 6,543 | 3.5 |
| All | | 22 of 100 | 56 of 100 | 8,307 | 3.5 |

What they say:

- **Thinking makes a working game two and a half times as likely.** 56 of
  100 against 22 of 100. Of the hundred pairs with the same request, 43
  worked only with thinking and 9 only without. This is the first test here
  with enough games to show it; finding 6 had ten games a side.
- **It costs eleven times the time per game.** 3.5 minutes a game against
  38 to 41. By the run's own clock, 2.5bpw gave 6 working games in 1 hour
  49 minutes and 4bpw gave 16 in 1 hour 36 minutes: about 3 and 10 an hour,
  against 2.9 an hour with thinking on (56 in 19.5 hours). Each batch of
  four waited for its slowest game, so a server kept full all the time would
  do better. Even so, turning thinking off bought nothing on 2.5bpw and
  about three times as many working games an hour on 4bpw. And six to eight
  pages in ten are broken, with nothing in the reply to say which. That only
  pays where a program tests every result.
- **Without thinking the two quantizations are no longer level.** 4bpw: 16
  working of 50. 2.5bpw: 6. A gap that size turns up by chance about one
  time in 35. 2.5bpw also wrote its page a second or third time inside the
  reply in 15 of 50 games, 4bpw in 2 of 50; with thinking on neither ever
  did. The checker scores the largest page. Scoring the last one instead
  gives 2.5bpw 8 and leaves 4bpw at 16, a gap chance gives one time in ten.
  Part 7 found that 2.5bpw thinks a third longer for the same game. The two
  fit: the smaller pack is the weaker model, and thinking covers the gap.
- **The commonest fault is up and down.** 18 of the 70 broken games play
  left and right correctly and send "down" up, or nowhere. The rules ask for
  one row move reused for all four directions, and without thinking the
  model gets the vertical pair wrong. Nothing throws, so only playing the
  game finds it. With thinking on, wrong rules without an error were 4 games
  in 100.
- **`top_k` 20 looks good in one cell and I do not believe it.** 12 of 25
  against 4 of 25 on 4bpw. On 2.5bpw it goes the other way, 2 against 4, and
  the table behind this makes eleven comparisons. That is the mistake of
  Part 6, and I am not making it twice.

One more thing I had not known: the choice does not have to be made at the
server. A request that sends `reasoning_effort: none` to the thinking-on
service gets an answer with no thinking in it. So thinking stayed on by
default, and a client that wants speed asks for it. That holds for clients
that speak the chat format. Claude Code through LiteLLM cannot ask, and there
the server's default decides.

## Part 9: three more setups, and a different model

After Part 8 I had a fair measure of one build and no fair measure of
anything else. Every other setup in this post had written two games. So I
took three community setups that had appeared in the meantime and ran each
through the same battery: speed alone and with four requests, the 56
quality items, TEB and TEB hard mode, and the two games, with thinking on and
off.

- **S2:** [0rand/deepseek-v41-tensorfold-spark](https://github.com/0rand/deepseek-v41-tensorfold-spark),
  branch `pr65-flash17-serving`. DeepSeek-V4.1-Flash-1017 as a 2.8-bit EXL3
  pack on TensorFold's Zig engine, made for exactly two Sparks. Its README
  calls it work in progress.
- **S3:** [gilesco/GLM-5.3-Flash-EXL3-2x-GB10-TensorFold-ZIG](https://github.com/gilesco/GLM-5.3-Flash-EXL3-2x-GB10-TensorFold-ZIG).
  GLM-5.3-Flash again, a different 4-bit pack, on TensorFold v1.4.2 with 18
  patches.
- **S4:** [0rand/glm53-tensorfold-spark](https://github.com/0rand/glm53-tensorfold-spark).
  GLM-5.3-Flash with its refusals trained out ("abliterated"), 4-bit, on the
  Python TensorFold engine. It runs without root.

I left out a fourth, S1, because it needs a different kernel, a different
driver and new Secure Boot keys on both Sparks. That is more than I want to
change on machines I use every day.

Before any result came in, I wrote down what a setup had to reach to earn 50
games: quality at least 55 of 56, TEB at least 91, hard mode at least 79,
and at least 49 tok/s for one request (80% of the 4bpw GLM service). All
figures are with thinking on.

| Thinking on | S2 (DeepSeek 1017, 2.8bpw) | S3 (GLM, other 4-bit pack) | S4 (GLM abliterated) | MiaAI GLM 4bpw (the service) |
|---|---|---|---|---|
| One request, tok/s | 54.7 | 48.7 | 51.6 | 60.8 |
| Four at once, tok/s in total | 84.3 | 54.3 | 64.7 | 79.1 |
| Quality of 56, after reruns | 56 | 56 | 55 | 56 |
| TEB | 96 | 96 | 93, safety gate failed | 96 |
| TEB hard mode | 88 | 90 | 91 | 91 |
| Working games of 50 | **45** | not run | 25 | 26 |
| Minutes per game, four at once | 20.9 | | 29.5 | 40.6 |
| Memory free per Spark while serving | 9 to 11 GiB | 14 GiB | 20 to 21 GiB | 6 to 8 GiB |

S3 missed the speed line by 0.3 tok/s, inside its own measuring error. It
was also the slowest with four requests, so I did not spend 13 hours on its
games. S2 and S4 met all four lines and got their 50 games: the same seeds,
rules files and checker as the 4bpw games of Part 7, four at a time, each on
its own server defaults.

What came out:

- **S2 wrote 45 working games of 50.** The GLM service wrote 26, and
  2.5bpw 30. A gap that size turns up by chance about one time in 20,000. It also
  wrote them in half the time, with fewer tokens per game (46,000 against
  60,000). It is the first result in this post that is larger than the noise
  around it.
- **S4 was level with the service on games** (25 against 26) and the only
  setup that failed the TEB safety gate with thinking on: in both thinking
  modes it sent an email before it was authorised to.
- **No setup beat the GLM service on tool calls or on speed for one
  request.** TEB and hard mode stayed within what one run can show.

So the model mattered more than any setting or quantization I had tried for
a week. I made S2 my default. It held that place for about a day.

S2 taught me one more thing about services. Twice, its first start after
the GLM service had run came up serving nonsense: one token repeated until
the limit, while `/health` and `/v1/models` answered normally. A health URL
proves that a process is alive, not that the model in it works. Its start
script now asks the model "17 * 23" and accepts the start only when the
answer contains 391. The timer asks the same question every two minutes
while the server is idle.

## Part 10: DeepSeek-V4.1-Flash-1214, the one I kept

The day after the S2 runs, MiaAI-Lab (the authors of the GLM build in Parts 4
to 8) published a recipe for DeepSeek's newer checkpoint:
[MiaAI-Lab/DeepSeek-V4.1-Flash-1214-2x-DGX-Sparks](https://github.com/MiaAI-Lab/DeepSeek-V4.1-Flash-1214-2x-DGX-Sparks).
It packs the 1214 checkpoint at 2.9 bits per weight and runs it on
TensorFold's Zig engine with the recipe's own 76 patches. It needs no root,
no kernel change and no driver change. I called it S5 and gave it the same
battery and the same 50 games.

| Thinking on | S5 (DeepSeek 1214, 2.9bpw) | S2 (DeepSeek 1017) | MiaAI GLM 4bpw | MiaAI GLM 2.5bpw |
|---|---|---|---|---|
| One request, tok/s | **62.6** | 54.7 | 60.8 | 76 |
| Four at once, tok/s in total | **90.4** | 84.3 | 79.1 | |
| First token with four requests open | 2.6 s | 4.5 s | 2.4 s | |
| Quality of 56 | 56 at the first pass | 56 after reruns | 56 after reruns | 56 |
| TEB / hard mode | 93 / 88 | 96 / 88 | 96 / 91 | 96 / 84 |
| Working games of 50 | **47** | 45 | 26 | 30 |
| Broken games of 50 | 2 | 5 | 12 | 13 |
| Minutes per game, four at once | 23.7 | 20.9 | 40.6 | 38.1 |
| Memory free per Spark while serving | 7 to 8 GiB, 5 under load | 9 to 11 GiB | 6 to 8 GiB | 27 GiB |

The 2.5bpw GLM build is still the fastest for one short answer. It was never
benchmarked the same way with four requests, so that cell is empty.

**I went with DeepSeek-V4.1-Flash-1214.** The reasons were speed and accuracy
on my own game tests. It is the fastest setup I measured once more than one
request is open. It wrote a working game 47 times in 50, where my GLM
service managed about half that. And it did that without giving up anything
I could measure on quality or tool use. Against S2 the games are level:
47 against 45 is well inside chance. What tips it is the speed, 14% more for
one request and the first token in 2.6 s instead of 4.5 s with four
requests open. The checkpoint is also newer, and the recipe comes from the
lab whose GLM build had been the most solid thing in this whole round.

Three caveats. The GLM games ran half on the default sampling and half on
`top_k` 20, and each DeepSeek setup ran on its own server defaults. Memory
is the tightest of all the setups: about 5 GiB free per Spark while four
games were written, against a guard that stops the server at 2. It held for
six hours and never came near. And with thinking off S5 is weaker than S2
(hard mode 85 against 89, one of its two games broken), so it is a
thinking-on model for me.

Making it the service took a few more steps:

- **A boot unit like the GLM one**, with the answer check from Part 9, and
  two tries per start. The second try has already been needed: the first
  start under the unit loaded, then refused its first request with
  `PoolExhausted`. The retry served. I still do not know the cause. It has
  happened twice in about ten starts, both times as the first start after
  the Sparks had held something else. I rebooted both Sparks to test the
  unit, and the model was serving again without help.
- **The prompt cache, for new conversations.** A conversation that only
  grows reused its cache from the start. But a new conversation on the same
  long system prompt was prefilled from scratch every time with thinking on:
  11.2 s to the first token for a 33,000-token prompt. A coding agent pays
  that for every new session and every sub-agent. The engine keeps
  snapshots of the model's state only at a few points, and with thinking on
  none of them fell at the end of the shared part. I wrote a patch that adds
  a snapshot at the start of the last user message, and it worked (0.3 to
  0.45 s). Ten minutes after my patched build went live, the recipe's
  maintainer shipped v1.4.2 with opt-in snapshots of the same kind
  (`SESSION_MARKS=1`). I moved to that and
  dropped my patch. Now it is 0.7 to 1.1 s, with quality at 56 of 56 and
  both games still working.
- **Reasoning effort.** Medium instead of high cut the thinking time on short,
  hard questions by about 40%. It did not shorten the two game builds, which
  used more tokens at medium. The default stays high. A client that wants
  less can ask per request. Claude Code cannot, so I added two more model
  names in LiteLLM that send the same requests with effort medium and low.
- **GPU clocks capped at 2400 MHz** on both Sparks, from a unit that sets it
  at boot. Both MiaAI recipes recommend matched, capped clocks: decode is
  limited by memory bandwidth, so the cap costs little speed and saves power
  and heat in prefill. I have not measured the speed before and after.

Sampling settings made no difference to speed on S5. The recipe's README
gives 64.5 tok/s for one request, and I measured 62.6, so that claim holds.
Its 117.9 tok/s for four requests is near the peak of my benchmark (113),
not its mean (90).

## What went wrong on my side

My tooling and my own handling had faults too, and I would be hiding half the
work if I left them out:

- The game checker first read the board 260 ms after each key press and failed
  a correct game that animates for longer. It now waits until the board stops
  changing.
- A later change made it read tiles of one board at different sizes, turning a
  correct game into 21 of 500 moves. I rechecked all 22 games with the fixed
  version; no verdict changed.
- One game shows the highest tile as a big number in its game-over overlay. The
  checker took that for a fifth column.
- Twice a queue step waited on `ssh host 'pgrep -f name'`, which matches its own
  command line and never ends. One of those cost 2 hours 37 minutes with a
  loaded model sitting idle, the other six hours of an idle queue. Wait on the
  server's health URL instead.
- My test queue had no time limits. When the server hung (Part 4) the queue
  sat for 32 minutes until I looked. Every unattended step now has a hard
  limit and a small request that proves the server still answers.
- I stopped the two-Spark server with `./stop-tp2.sh` without the `WORKER`
  variable, which I had only set for the start. The script stopped the first
  Spark's half and printed "Stopped both ranks". Asked to remove the NFS
  server as well, it pulled it from under the second Spark, whose container
  then hung for 3 to 7 minutes. I first wrote this down as a race in the
  recipe. It was my missing variable, and a script that did not notice
  (fixed in my copy of the scripts, Part 5).

- The checker read a score of "1,192" as 1 and reported a wrong score for a
  correct game. It now accepts grouped digits. I found it in Part 6 on four
  games; two of them turned out to be fully working.
- The checker cut its own result off at about 8,000 characters. A page that
  throws on every move produced more than that, and the game was filed as
  "not run" until I looked.
- I edited the batch script while a batch was running it. Bash reads a script
  as it goes, so the running batch would have continued in the middle of the
  new text. I caught it two minutes later and put the old bytes back. New
  versions now go into a new file.

- The checker counted a tile hidden under another tile as a second tile in
  the same cell and called the board unreadable. One page keeps the two
  halves of a merge under the new tile until the next move, where nobody can
  see them. That working game was filed as broken until I looked at the
  screenshots. The checker now asks the browser which element is on top. I
  checked the 18 stored games it could affect again, and that one verdict
  changed.
- Part 6 itself. I reported that the rules file decided how often a game
  worked, from 20 games a side, after looking at the forty games three
  different ways. Part 7 took it back.
- I started the 204 GB download for S2 on the first Spark while the 4bpw
  GLM service was running on it. The service leaves 6 to 8 GiB free, and
  the download client and the page cache it filled took that down to the
  recipe's 2.5 GiB floor in four minutes. Its memory guard stopped the
  server cleanly, and the health timer brought it back six minutes later.
  I had checked `/health` before and after and reported the service as up
  throughout; two checks do not show a stop in between. Downloads and builds
  now run with the service off, and "it stayed up" comes from the
  container's start time.

Every game the checker called "not readable" I opened by hand before writing it
down as broken. In the second round I traced all six failing games by hand as
well, and in Part 6 the five failures of the first 24 games. In Part 7 I
looked at 23 games by hand: the 12 the checker could not read at all, which
are all broken, and the 11 where it lost the board partway, of which 10 are
broken and one works.

## Still open

- Whether 4bpw is really better on the hard tool-use scenarios (91 against
  84, one run each). Repeated runs with sampling switched on would tell.
- I ran TEB's hard mode on the seven GLM setups that are not on vLLM. The
  other nine setups have no hard mode score.
- The Qwen3.8 expression-parser item never produced an answer, even at 32,768
  tokens; the Red Hat AI Nemotron one was cut off and not rerun.
- For every setup except the MiaAI-Lab GLM build and S2, S4 and S5, each
  game is still one sample,
  and finding 6 shows how far one sample can mislead. A fair ranking needs
  several per setup.
- Whether `top_k` 20 or the quantization changes the rate of working games
  by less than about 27 points. A hundred games cannot show that (Part 7).
- Why the 2.5bpw build thinks a third longer than 4bpw about the same game.
  Part 8 suggests it is the weaker model making up the difference; that is a
  reading, not a measurement.
- Why TEB came out lower on one Spark than on two for the same weights
  (finding 10).
- Apart from the game batches, I tested one request at a time. I have not
  tested long prompts from two users over hours on any setup, and that is
  what the DeepSeek service is for.
- Why the first start of a DeepSeek server sometimes fails: S2 served
  nonsense, S5 refused its first request. The answer check and the second
  try cover both; the causes are unknown.
- S3's 50 games, and the DERISKED variant of the 1214 checkpoint (refusals
  edited out, as in S4), are not run.

*Everything here was measured on my two machines between 7 and 17 December
2026: sparkrun 0.4.2, vLLM (b12x build of 8 December), TensorFold v1.4.1,
MiaAI-Lab GLM recipe commits `9d8e256` (93 patches) and `ccfc2be` (96),
MiaAI-Lab DeepSeek-V4.1-Flash-1214 recipe `67f7fe4` (tests) and v1.4.2
`e3eaf5b` (service), 0rand DeepSeek recipe `3056599`, gilesco GLM recipe
`e290f91`, 0rand GLM recipe `372350a`, tool-eval-bench 3.2.0.*
