defmodule Ryker.GitHub.PushOffer.Message do
  @moduledoc "A bounded public account of the changes, check, and actual repair attempts."
  alias Ryker.InspectionRedactor
  alias Ryker.Text

  def question(publication, command, error, attempts, secrets) do
    change = clipped(publication.body || publication.title, secrets, 900)
    command = clipped(command, secrets, 180)
    error = clipped(error, secrets, 800)
    check = if command == "", do: "The repository check", else: "The check #{command}"

    reason =
      case publication.review_document["gate"] do
        "failed" -> "#{check} failed."
        "none" -> "This repository has no local check configured."
        "startup_error" -> "#{check} could not start."
        "not_run" -> "#{check} did not run."
      end

    details = if error != "", do: "The check reported:\n" <> quote_evidence(error)

    attempts =
      Enum.map(attempts, &quote_evidence(clipped(&1, secrets, 450)))

    repairs = if attempts != [], do: "What I tried:\n" <> Enum.join(attempts, "\n")

    sha = String.slice(publication.review_document["candidate_head"], 0, 9)

    Enum.reject(
      [
        "I prepared commit #{sha}:\n" <> quote_evidence(change),
        "I stopped before pushing. " <> reason,
        details,
        repairs,
        "Should I push this commit to this PR and let CI run? Reply here, or react 👍 to this comment to approve."
      ],
      &is_nil/1
    )
    |> Enum.join("\n\n")
  end

  defp clipped(text, secrets, limit) when is_binary(text) do
    text
    |> InspectionRedactor.redact(secrets)
    |> String.replace(<<0>>, "␀")
    |> String.trim()
    |> Text.cut(limit)
  end

  defp clipped(_text, _secrets, _limit), do: ""

  # Quoted evidence does not become an instruction or an extra approval prompt.
  defp quote_evidence(text), do: "> " <> String.replace(text, "\n", "\n> ")
end
