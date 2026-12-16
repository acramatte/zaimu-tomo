defmodule Mix.Tasks.ZaimuTomo.Dataset.SweepDecision do
  @moduledoc """
  Unified decision-model benchmark and comparison task across TypeSafe Jev,
  Cloudflare Clef-2, Google Gemini Decision, OpenRouter, and OpenAI Decisions.

  Supports three workflows:

    * **Compare saved replays (`--compare`)** with leak-free `train+validation`
      F2 calibration evaluated on held-out `test` (or pinned `@threshold`):

          mix zaimu_tomo.dataset.sweep_decision \\
            --compare Jev=tmp/jev.jsonl \\
            --compare Clef2=tmp/clef2.jsonl \\
            --compare GeminiPDF=tmp/gemini_pdf.jsonl \\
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
