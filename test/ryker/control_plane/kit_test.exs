defmodule Ryker.ControlPlane.KitTest do
  # Chat's reaction controls and the prompt document each derived these ids by
  # hand until 2026-10-08.
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Ryker.ControlPlane.{Kit, OutboundLink}

  # Clicking the icon inside an external entity link used to replace the console.
  test "both the name and nested icon carry their destination on each render" do
    origin = OutboundLink.browser_origin(URI.parse("http://127.0.0.1:4321/conversations"))

    for {href, targets} <- [
          {"https://example.test/run", ["_blank", "_blank"]},
          {"http://127.0.0.1:4321/conversations/1", []},
          {"/conversations/1", []},
          {"mailto:help@example.test", []}
        ] do
      row =
        render_component(&Kit.entity_row/1,
          name: "Run",
          icon: :link,
          href: href,
          link_origin: origin
        )

      anchors = row |> LazyHTML.from_fragment() |> LazyHTML.query("a")
      assert LazyHTML.attribute(anchors, "href") == [href, href]
      assert LazyHTML.attribute(anchors, "target") == targets
    end
  end

  test "content with no ref of its own gets the same DOM id on every render" do
    id = Kit.content_id("lab-reaction", "1712345678.000100:thumbsup")

    assert id == Kit.content_id("lab-reaction", "1712345678.000100:thumbsup")
    assert id =~ ~r/\Alab-reaction-[0-9a-f]{16}\z/
  end
end
