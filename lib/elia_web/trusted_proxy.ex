defmodule EliaWeb.TrustedProxy do
  @moduledoc """
  The peers whose forwarded headers are read (SOCK-6).

  A request's address is what decides a `/recover` POST's origin (RECOVER-13)
  and the preview's host (SERVE-5), and behind a proxy that address is the
  proxy's. A peer `ELIA_TRUSTED_PROXIES` names — a comma-separated list of
  addresses and CIDR blocks — has `X-Forwarded-Proto` and `X-Forwarded-Host`
  read; every other peer's are ignored, so a client that is not the proxy
  cannot pass itself off as another scheme or host. An empty list trusts
  nothing, which is the ordinary install.
  """

  import Plug.Conn, only: [get_req_header: 2]

  @forwarded ["x-forwarded-proto", "x-forwarded-host"]

  @doc """
  The first value of the forwarded header `name`, or nil — nil as well when the
  request's peer is not a trusted proxy (SOCK-6), so a caller reads a forwarded
  header through this and nowhere else.
  """
  @spec header(Plug.Conn.t(), String.t()) :: String.t() | nil
  def header(%Plug.Conn{} = conn, name) when name in @forwarded do
    if trusted?(conn.remote_ip), do: first(get_req_header(conn, name))
  end

  @doc "Whether `peer` — a request's address — is one the list names (SOCK-6)."
  @spec trusted?(term()) :: boolean()
  def trusted?(peer) do
    case normalise(peer) do
      nil -> false
      ip -> Enum.any?(entries(), &matches?(ip, &1))
    end
  end

  @doc """
  The configured entries, each an address or a CIDR block (SOCK-6). Read from
  `config :elia, EliaWeb.TrustedProxy, trusted_proxies:`, which
  `ELIA_TRUSTED_PROXIES` sets; an empty list by default.
  """
  @spec entries() :: [String.t()]
  def entries do
    :elia
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:trusted_proxies)
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  The entries that name no peer — a typo, or a prefix outside its family — which
  SOCK-6 makes name nothing. The server logs them at boot, so a list that
  stopped trusting anything says so rather than leaving a proxied `/recover`
  refusing and a preview not recognising its own host, with nothing to read.
  """
  @spec ignored() :: [String.t()]
  def ignored, do: Enum.reject(entries(), &names_a_peer?/1)

  defp names_a_peer?(entry) do
    case String.split(entry, "/", parts: 2) do
      [address] ->
        not is_nil(parse(address))

      [address, prefix] ->
        with net when not is_nil(net) <- parse(address),
             {bits, ""} <- Integer.parse(prefix) do
          bits >= 0 and bits <= size(net)
        else
          _other -> false
        end
    end
  end

  defp matches?(ip, entry) do
    case String.split(entry, "/", parts: 2) do
      [address] ->
        parse(address) == ip

      [address, prefix] ->
        with net when not is_nil(net) <- parse(address),
             {bits, ""} <- Integer.parse(prefix),
             true <- bits >= 0 and bits <= size(net) do
          blocked?(ip, net, bits)
        else
          _other -> false
        end
    end
  end

  # Both the address and the block are integers of the same width, so a prefix
  # is a division by the width that is left open.
  defp blocked?(ip, net, bits) do
    if size(ip) == size(net) do
      left = size(net) - bits
      div(to_integer(ip), pow(2, left)) == div(to_integer(net), pow(2, left))
    else
      false
    end
  end

  defp size(address) when tuple_size(address) == 4, do: 32
  defp size(address) when tuple_size(address) == 8, do: 128
  defp size(_other), do: 0

  defp to_integer(address) when tuple_size(address) == 4,
    do: Enum.reduce(Tuple.to_list(address), 0, &(&2 * 256 + &1))

  defp to_integer(address) when tuple_size(address) == 8,
    do: Enum.reduce(Tuple.to_list(address), 0, &(&2 * 65_536 + &1))

  defp pow(base, exponent), do: Integer.pow(base, exponent)

  defp parse(address) when is_binary(address) do
    case :inet.parse_address(String.to_charlist(address)) do
      {:ok, ip} -> normalise(ip)
      {:error, _reason} -> nil
    end
  end

  defp parse(_address), do: nil

  # An IPv4 address a socket reports in its IPv6 form is the address itself.
  defp normalise({0, 0, 0, 0, 0, 0xFFFF, high, low}) do
    {div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)}
  end

  defp normalise(address) when is_tuple(address) and tuple_size(address) in [4, 8] do
    if Enum.all?(Tuple.to_list(address), &(is_integer(&1) and &1 >= 0)) do
      address
    end
  end

  defp normalise(_peer), do: nil

  defp first([value | _rest]) do
    case value |> String.split(",") |> List.first() |> String.trim() do
      "" -> nil
      text -> text
    end
  end

  defp first([]), do: nil
end
