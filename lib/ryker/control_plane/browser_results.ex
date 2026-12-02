defmodule Ryker.ControlPlane.BrowserResults do
  @moduledoc "Repository-protected charts, images and browser checks from a task."
  import Plug.Conn
  alias Ryker.Artifacts
  alias Ryker.ControlPlane.{PathRef, Paths, PublicPage, Units}

  def call(conn, action, token, options) do
    case Artifacts.shared_results(conn.path_params["turn"], token, options) do
      {:ok, result} -> respond(conn, action, result)
      {:error, _unavailable} -> unavailable(conn)
    end
  end

  defp respond(conn, :browser_results, result) do
    PublicPage.page(conn, 200, result.title, html(result),
      repository: result.repository,
      timeline_href: Paths.request_attempt(result.turn.episode_id, result.turn.id)
    )
  end

  defp respond(conn, :result_image, result) do
    with {:ok, ref} <- PathRef.decode(conn.path_params["ref"]),
         artifact when not is_nil(artifact) <- Enum.find(result.artifacts, &(&1.ref == ref)) do
      image(conn, artifact)
    else
      _unavailable -> unavailable(conn)
    end
  end

  def html(result) do
    [
      ~s(<div class="browser-results">),
      Enum.map(result.reports, &report(&1, result)),
      images(result),
      "</div>"
    ]
  end

  defp images(%{reports: [], artifacts: [], missing_images: 0}),
    do: "<p>No results available.</p>"

  defp images(%{artifacts: [], missing_images: 0}), do: ""

  defp images(result) do
    [
      ~s(<div class="result-gallery">),
      Enum.map(result.artifacts, &figure(&1, result.turn.id)),
      "</div>",
      if(result.missing_images > 0, do: "<p>Some images are unavailable.</p>", else: "")
    ]
  end

  defp report(report, result) do
    doc = report.document

    [
      "<section class=\"browser-report\"><h2>",
      PublicPage.escape(doc["title"]),
      "</h2><p>Observed ",
      PublicPage.escape(doc["observed_at"]),
      " · Recorded ",
      PublicPage.escape(DateTime.to_iso8601(report.inserted_at)),
      "</p><details><summary>Tested revision</summary><dl><dt>Commit reported by task</dt><dd><code>",
      PublicPage.escape(doc["revision"]["commit"]),
      "</code></dd><dt>Tree reported by task</dt><dd><code>",
      PublicPage.escape(doc["revision"]["tree"]),
      "</code></dd><dt>Uncommitted changes</dt><dd>",
      if(doc["revision"]["dirty"], do: "Yes", else: "No"),
      "</dd><dt>Starting commit pinned by Ryker</dt><dd><code>",
      PublicPage.escape(get_in(report.source, ["binding", "selected_commit"]) || "Unavailable"),
      "</code></dd></dl></details>",
      Enum.map(doc["cases"], &test_case(&1, result)),
      "</section>"
    ]
  end

  defp test_case(test, result) do
    screenshot = test["screenshot"]

    image =
      Enum.find(
        result.artifacts,
        &(&1.name == screenshot and &1.sha256 == test["screenshot_sha256"])
      )

    [
      "<article class=\"browser-case\"><div class=\"browser-case-heading\"><h3>",
      PublicPage.escape(test["name"]),
      "</h3><span class=\"browser-result-status\" data-status=\"",
      test["status"],
      "\">",
      PublicPage.escape(String.capitalize(test["status"])),
      "</span></div><p>",
      Integer.to_string(test["viewport"]["width"]),
      " × ",
      Integer.to_string(test["viewport"]["height"]),
      "</p><ol>",
      Enum.map(test["steps"], &["<li>", PublicPage.escape(&1), "</li>"]),
      "</ol><dl><dt>Expected</dt><dd>",
      PublicPage.escape(test["expected"]),
      "</dd><dt>Observed</dt><dd>",
      PublicPage.escape(test["observed"]),
      "</dd></dl>",
      screenshot_link(screenshot, image, result.turn.id),
      "</article>"
    ]
  end

  defp screenshot_link(nil, _image, _turn), do: ""

  defp screenshot_link(_name, nil, _turn),
    do: "<p class=\"hint\">Screenshot not retained yet or expired.</p>"

  defp screenshot_link(name, image, turn),
    do: ["<a href=\"", image_path(turn, image.ref), "\">Open ", PublicPage.escape(name), "</a>"]

  defp figure(artifact, turn) do
    path = image_path(turn, artifact.ref)

    title = PublicPage.escape(image_title(artifact))

    [
      ~s(<figure class="result-figure"><img loading="lazy" src="),
      path,
      ~s(" alt="),
      title,
      ~s("><figcaption><span>),
      PublicPage.escape(image_caption(artifact)),
      ~s(</span><a href="),
      path,
      ~s(" aria-label="Full size: ),
      title,
      ~s(">Full size<span aria-hidden="true"> ↗</span></a></figcaption></figure>)
    ]
  end

  defp image_title(%{ref: "artifact:chart:" <> _, name: name}),
    do: String.replace_suffix(name, ".png", "")

  defp image_title(artifact), do: artifact.name

  # Ryker's renderer already prints the chart title inside the PNG.
  defp image_caption(%{ref: "artifact:chart:" <> _, byte_size: bytes}),
    do: "PNG · " <> Units.bytes(bytes)

  defp image_caption(artifact), do: artifact.name

  defp image_path(turn, ref),
    do: "/github/actions/results/#{turn}/images/#{URI.encode(ref, &URI.char_unreserved?/1)}"

  # The stored type and bytes are verified by Artifacts.Outputs; HTML and SVG are refused there.
  # sobelow_skip ["XSS.SendResp"]
  defp image(conn, artifact) do
    conn
    |> put_resp_header("content-type", artifact.media_type)
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header(
      "content-disposition",
      "inline; filename*=UTF-8''" <> URI.encode(artifact.name, &URI.char_unreserved?/1)
    )
    |> send_resp(200, artifact.data)
    |> halt()
  end

  defp unavailable(conn) do
    PublicPage.page(
      conn,
      404,
      "Results unavailable",
      "<p>These results have expired, are not retained, or your GitHub account does not have access to the repository.</p>"
    )
  end
end
