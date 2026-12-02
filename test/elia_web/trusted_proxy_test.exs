defmodule EliaWeb.TrustedProxyTest do
  # SOCK-6: which peer's forwarded headers are read, and that a peer that is not
  # named in `ELIA_TRUSTED_PROXIES` has them ignored (`specs/socket-origin.md`).
  use ExUnit.Case, async: false

  alias EliaWeb.TrustedProxy

  setup do
    previous = Application.get_env(:elia, TrustedProxy)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:elia, TrustedProxy, previous),
        else: Application.delete_env(:elia, TrustedProxy)
    end)

    :ok
  end

  defp trusted(entries),
    do: Application.put_env(:elia, TrustedProxy, trusted_proxies: entries)

  defp conn_from(ip) do
    Plug.Test.conn(:get, "/")
    |> Map.put(:remote_ip, ip)
    |> Plug.Conn.put_req_header("x-forwarded-proto", "https, http")
    |> Plug.Conn.put_req_header("x-forwarded-host", "app.example.com, inner.example.com")
  end

  # SOCK-6: with nothing configured no forwarded header is read at all.
  test "an empty list trusts nothing" do
    refute TrustedProxy.trusted?({127, 0, 0, 1})
    assert TrustedProxy.header(conn_from({127, 0, 0, 1}), "x-forwarded-proto") == nil
    assert TrustedProxy.entries() == []
  end

  test "an address names one peer" do
    trusted(["10.0.0.5"])

    assert TrustedProxy.trusted?({10, 0, 0, 5})
    refute TrustedProxy.trusted?({10, 0, 0, 6})
  end

  test "a CIDR block names its range and nothing outside it" do
    trusted(["192.168.1.0/24"])

    assert TrustedProxy.trusted?({192, 168, 1, 0})
    assert TrustedProxy.trusted?({192, 168, 1, 255})
    refute TrustedProxy.trusted?({192, 168, 2, 0})
    refute TrustedProxy.trusted?({192, 167, 255, 255})
  end

  test "a prefix of no bits names every address of its family and no other" do
    trusted(["0.0.0.0/0"])

    assert TrustedProxy.trusted?({203, 0, 113, 7})
    refute TrustedProxy.trusted?({0, 0, 0, 0, 0, 0, 0, 1})
  end

  test "an IPv6 address and an IPv6 block are read the same way" do
    trusted(["fd00::/8"])

    assert TrustedProxy.trusted?({0xFD00, 0, 0, 0, 0, 0, 0, 1})
    refute TrustedProxy.trusted?({0xFE00, 0, 0, 0, 0, 0, 0, 1})
    refute TrustedProxy.trusted?({10, 0, 0, 5})
  end

  # The address a socket reports in its IPv6 form is the IPv4 address itself.
  test "an IPv4 peer in its mapped form is the address itself" do
    trusted(["10.0.0.5"])

    assert TrustedProxy.trusted?({0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0005})
  end

  test "an entry that is not an address names nothing" do
    trusted(["not-an-address", "10.0.0.5/99", "", "  "])

    refute TrustedProxy.trusted?({10, 0, 0, 5})
    assert TrustedProxy.entries() == ["not-an-address", "10.0.0.5/99"]
  end

  # SOCK-6: the server logs the entries that name nobody, so a list that
  # silently stopped trusting anything is read rather than hunted for.
  test "the entries that name no peer are the ones reported" do
    trusted([
      "10.0.0.5",
      "192.168.1.0/24",
      "fd00::/8",
      "not-an-address",
      "10.0.0.5/99",
      "fd00::/129"
    ])

    assert TrustedProxy.ignored() == ["not-an-address", "10.0.0.5/99", "fd00::/129"]
  end

  test "nothing is reported when every entry names a peer" do
    trusted(["10.0.0.5", "192.168.1.0/24", "0.0.0.0/0"])
    assert TrustedProxy.ignored() == []

    trusted([])
    assert TrustedProxy.ignored() == []
  end

  # SOCK-6, RECOVER-13, SERVE-5: the first value of the header, and only from a
  # peer the list names.
  test "a forwarded header is read only from a trusted peer" do
    conn = conn_from({10, 0, 0, 5})

    assert TrustedProxy.header(conn, "x-forwarded-proto") == nil

    trusted(["10.0.0.5"])

    assert TrustedProxy.header(conn, "x-forwarded-proto") == "https"
    assert TrustedProxy.header(conn, "x-forwarded-host") == "app.example.com"
    assert TrustedProxy.header(conn_from({10, 0, 0, 6}), "x-forwarded-proto") == nil
  end
end
