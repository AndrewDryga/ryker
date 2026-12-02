defmodule Ryker.ControlPlane.OutboundLink do
  @moduledoc "Native anchor attributes for links whose destination comes from a recorded result."

  # A tunnel can expose the console over HTTPS while the first render sees
  # the HTTP backend. LiveView navigation carries the browser's own URL.
  def browser_origin(%URI{} = uri, published_url \\ nil) do
    published = if published_url, do: URI.parse(published_url)

    if published && published.host == uri.host &&
         uri.host not in ["localhost", "127.0.0.1", "::1"],
       do: origin(published),
       else: origin(uri)
  end

  def attributes(href, current \\ nil, local \\ [])

  def attributes(href, current, local) when is_binary(href) do
    case URI.parse(href) do
      %URI{host: host, scheme: scheme} = uri
      when is_binary(host) and scheme in [nil, "http", "https"] ->
        if outside?(uri, current), do: [target: "_blank", rel: "noopener noreferrer"], else: local

      _other ->
        local
    end
  end

  def attributes(_absent, _current, local), do: local

  defp outside?(%URI{scheme: nil} = uri, {scheme, _, _} = current) do
    outside?(%{uri | scheme: scheme, port: uri.port || URI.default_port(scheme)}, current)
  end

  defp outside?(uri, current), do: origin(uri) != current

  defp origin(%URI{scheme: scheme, host: host, port: port}),
    do: {scheme, if(host, do: String.downcase(host)), port}
end
