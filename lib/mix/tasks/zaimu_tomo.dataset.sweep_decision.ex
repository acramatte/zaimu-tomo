defmodule Mix.Tasks.ZaimuTomo.Dataset.SweepDecision do
  @moduledoc """
  Unified decision-model benchmark and comparison task across TypeSafe Jev,
  Cloudflare Clef-2, Google Gemini Decision, OpenRouter, and OpenAI Decisions.

  Supports three workflows:

    * **Compare saved replays (`--compare`)** with leak-free `train+validation`
      F2 (or `--calibrate-by cost`) calibration evaluated on held-out `test`
      (or pinned `@threshold`), including end-to-end **cost per correctly
      automated invoice** across extraction, verification, retries, and human
      review:

          mix zaimu_tomo.dataset.sweep_decision \\
            --compare Jev=tmp/jev.jsonl \\
            --compare Clef2=tmp/clef2.jsonl \\
            --compare GeminiPDF=tmp/gemini_pdf.jsonl \\
            --human-review-cost 1.50 \\
            --ocr-cost-per-page 0.001 \\
            --model-price Clef2=0.0003 \\
            --model-price prod_verifier=0.50/1.50 \\
            --rank-by cost \\
            --output-json tmp/decision_compare.json

    * **Execute and compare specs (`--specs`)** in one command:

          mix zaimu_tomo.dataset.sweep_decision \\
            --input tmp/canonical.jsonl \\
            --specs typesafe:jev-1.14.0,cloudflare:clef-2,google:gemini-decision-2@pdf \\
            --documents-dir tmp/docs \\
            --save-dir tmp/replays

    * **Single-model sweep / PDF replay** (delegates to `JevThresholdSweep`):

          mix zaimu_tomo.dataset.sweep_decision \\
            --input tmp/canonical.jsonl --replay --provider google \\
            --model gemini-decision-2 --input-mode pdf --documents-dir tmp/docs
  Only `--specs` and `--replay` call providers. Document modes send raw files
  to Google. Keep replay files private. Use canonical data for calibration:
  `eval/*.jsonl` contains test rows only and requires a pinned threshold.
  See `mix help zaimu_tomo.dataset.sweep_jev` for shared options.
  """
  @shortdoc "Benchmark decision models or compare saved replays offline"
  use Mix.Task

  @impl Mix.Task
  defdelegate run(args), to: Mix.Tasks.ZaimuTomo.Dataset.SweepJev
end
