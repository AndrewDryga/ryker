defmodule Ryker.Accounting.Pricing do
  @moduledoc """
  Cost estimates from the prices saved in Settings › Model prices, for work
  whose provider reported no cost. An estimate is an API-equivalent figure,
  never a provider-reported charge or a subscription bill.

  A call is priced at the latest price saved for its provider and model (its
  effort and account removed) that took effect on or before the UTC day it
  was recorded, so a new price never reaches back to earlier work. A model no
  saved price covers stays unpriced rather than free.
  """
  alias Ryker.Accounting.Execution
  alias Ryker.Repo
  alias Ryker.Settings

  # The prices a new installation starts with; after that the saved prices
  # are the only ones any estimate reads, and the Models page offers the models they price.
  # 5.6 verified 2026-09-05; 6 and 6.1 verified 2026-10-25; 6.2 and 6.1 Terra verified
  # 2026-11-21, which Codex's own model list offers from client 0.166.0 and 0.153.0:
  # https://developers.openai.com/api/docs/models
  # https://developers.openai.com/api/docs/pricing
  # Codex ACP src/TokenCount.ts reports fresh input separately from cache reads;
  # output includes reasoning, so these carry no reasoning price. Turns can
  # contain several provider calls. Their context lengths, cache writes,
  # service tiers and tool fees are unavailable, so these are baseline
  # estimates at this rate-card date, not historical invoices.
  # Claude verified 2026-11-20 at https://platform.claude.com/docs/en/about-claude/pricing,
  # for the models the worker's Claude Code (2.1.319) runs, and Fable 5.2 on 2026-11-21, which
  # the worker's Claude Code 2.1.330 and its adapter 0.109.0 accept. Haiku 5.5 is priced for
  # prompts up to 100,000 tokens; longer ones cost five times as much.
  @openai "https://developers.openai.com/api/docs/pricing"
  @anthropic "https://platform.claude.com/docs/en/about-claude/pricing"
  @defaults %{
    # Also offered by the pinned Codex client. Verified on 2026-12-21.
    "codex:gpt-5.5" =>
      {"5", "0.50", "30", ~D[2026-12-21], "https://developers.openai.com/api/docs/models/gpt-5.5"},
    "codex:gpt-5.6-sol" => {"4", "0.40", "20", ~D[2026-09-05], @openai},
    "codex:gpt-5.6-terra" => {"2", "0.20", "12", ~D[2026-09-05], @openai},
    "codex:gpt-5.6-luna" => {"0.20", "0.02", "1.20", ~D[2026-09-05], @openai},
    # Same baseline as the pinned Coop worker's Codex rate card (client 0.177.0+).
    "codex:gpt-6.3-astra" => {"8", "0.40", "40", ~D[2026-12-21], @openai},
    "codex:gpt-6.2-astra" => {"8", "0.40", "40", ~D[2026-11-21], @openai},
    "codex:gpt-6.2-sol" => {"2", "0.10", "10", ~D[2026-11-21], @openai},
    "codex:gpt-6.1-terra" => {"1", "0.05", "5", ~D[2026-11-21], @openai},
    "codex:gpt-6.1-sol" => {"2", "0.10", "10", ~D[2026-10-25], @openai},
    "codex:gpt-6-astra" => {"10", "1", "50", ~D[2026-10-25], @openai},
    "codex:gpt-6-sol" => {"2", "0.20", "10", ~D[2026-10-25], @openai},
    "codex:gpt-6-luna" => {"0.10", "0.01", "0.50", ~D[2026-10-25], @openai},
    "claude:claude-fable-5-2" => {"8", "0.20", "40", ~D[2026-11-21], @anthropic},
    "claude:claude-fable-5-1" => {"10", "0.25", "50", ~D[2026-11-20], @anthropic},
    "claude:claude-opus-5-5" => {"4", "0.20", "20", ~D[2026-11-20], @anthropic},
    "claude:claude-sonnet-5-5" => {"2", "0.10", "10", ~D[2026-11-20], @anthropic},
    "claude:claude-haiku-5-5" => {"0.10", "0.01", "0.50", ~D[2026-11-20], @anthropic}
  }

  @doc "The prices a new installation's Model prices start with."
  def settings_defaults do
    Enum.map(@defaults, fn {target, {input, cached, output, day, provenance}} ->
      %{
        execution_target: target,
        input_usd_per_million: Decimal.new(input),
        cached_input_usd_per_million: Decimal.new(cached),
        output_usd_per_million: Decimal.new(output),
        effective_from: day,
        provenance: provenance
      }
    end)
  end

  @doc "The saved prices that made at least one estimate in an enriched ledger query."
  @spec used(Ecto.Queryable.t()) :: [Settings.PricingRate.t()]
  def used(ledger) do
    ledger
    |> Execution.Query.priced_rate_ids()
    |> Settings.PricingRate.Query.by_ids()
    |> Settings.PricingRate.Query.ordered_by_target()
    |> Repo.all()
  end

  @doc """
  The saved price in effect for one call to `target` on `day`, by the same
  rule as the ledger, or `{:error, :not_found}` when no saved price covers it.
  """
  @spec fetch_in_effect(String.t(), Date.t()) ::
          {:ok, Settings.PricingRate.t()} | {:error, :not_found}
  def fetch_in_effect(target, %Date{} = day) when is_binary(target),
    do: target |> Settings.PricingRate.Query.in_effect(day) |> Repo.fetch()

  @doc """
  What one call's tokens cost at a saved price, in US dollars, by the same
  arithmetic as the ledger: fresh input, cache reads and output at their
  prices, and reasoning only at a reasoning price of its own.
  """
  @spec estimate(Settings.PricingRate.t(), map()) :: Decimal.t()
  def estimate(%Settings.PricingRate{} = rate, usage) do
    [
      {usage.input, rate.input_usd_per_million},
      {usage.cached, rate.cached_input_usd_per_million},
      {usage.output, rate.output_usd_per_million},
      {usage.reasoning, rate.reasoning_usd_per_million}
    ]
    |> Enum.reject(fn {_count, rate} -> is_nil(rate) end)
    |> Enum.reduce(Decimal.new(0), fn {count, rate}, sum ->
      Decimal.add(sum, Decimal.mult(count || 0, rate))
    end)
    |> Decimal.div(1_000_000)
  end
end
