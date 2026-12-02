defmodule Ryker.NativeChartTest do
  use ExUnit.Case, async: false
  alias Ryker.Charts

  unless System.get_env("RYKER_CHART_RENDERER"), do: @moduletag(:skip)

  test "all five chart tools render labelled PNGs at twice the specified dimensions" do
    for {type, data} <- [
          {"line", [%{"x" => "2026-01-01", "y" => 1}]},
          {"scatter", [%{"x" => 2, "y" => 3}]},
          {"bar", [%{"x" => "A", "y" => 2}]},
          {"heatmap", [%{"x" => "A", "y" => "B", "value" => 2}]},
          {"histogram", [%{"x" => 1}]}
        ] do
      args = %{
        "type" => type,
        "title" => "Local observations",
        "x_label" => "Input",
        "y_label" => "Value",
        "data" => data
      }

      assert {:ok, spec} = Charts.Spec.build(args)

      assert {:ok, <<137, "PNG\r\n", 26, 10, 13::32, "IHDR", w::32, h::32, _::binary>>} =
               Charts.render(args)

      assert w >= spec["width"] * 2
      assert h >= spec["height"] * 2
    end
  end

  test "chart rendering refuses external data even inside a layer" do
    for url <- ["http://127.0.0.1/chart-data", "file:///etc/hosts"] do
      spec = %{
        "title" => %{"text" => "External"},
        "data" => %{"values" => []},
        "layer" => [%{"data" => %{"url" => url}, "mark" => "point"}]
      }

      assert Charts.Local.render(spec, []) == {:error, :chart_render_failed}
    end
  end

  test "the renderer ships the original regular and semibold fonts" do
    for {name, digest} <- [
          {"Regular", "975dcda37d80f038dcd143c22e33ca2d97a0cc5a929aace1c749153b0fe1afa5"},
          {"SemiBold", "a20caf8286023a6a7a85e40b1d2a4ae9fc3e3b1f9eda8f4c542dd4986af67bb1"}
        ] do
      font = File.read!(Application.app_dir(:ryker, "priv/charts/fonts/IBMPlexSans-#{name}.ttf"))
      assert Base.encode16(:crypto.hash(:sha256, font), case: :lower) == digest
    end
  end
end
