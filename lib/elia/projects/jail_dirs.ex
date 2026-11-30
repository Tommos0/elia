defmodule Elia.Projects.JailDirs do
  @moduledoc """
  The directories a project names for its chats' jails (PROJ-60 - PROJ-62,
  ISOL-34).

  A project names them as the lines of a field: the absolute path of a directory
  to bind read-write, or the same with `ro:` in front of it for one bound
  read-only (PROJ-61). A line that is not an absolute path, that names no
  directory that exists, that cannot be followed (WS-5), or that points at
  Elia's own data directory or the settings database — or at a directory that
  holds either — is refused with the reason (PROJ-62): a jail that held them
  would not be a jail (ISOL-4, ISOL-5).
  """

  alias Elia.{Settings, Workspace}

  @type entry :: %{path: binary(), ro: boolean()}

  @doc """
  The entries `text` names, in the order they are written, or the first line
  that is refused (PROJ-61, PROJ-62). A path named twice is one entry, keeping
  the form of the line it was named on first.
  """
  @spec parse(term()) :: {:ok, [entry()]} | {:error, binary()}
  def parse(text) when is_binary(text), do: text |> String.split(~r/\r?\n/) |> parse()

  def parse(entries) when is_list(entries) do
    entries
    |> Enum.map(&line/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, entries} ->
      case entry(raw) do
        {:ok, entry} -> {:cont, {:ok, entries ++ [entry]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.uniq_by(entries, & &1.path)}
      error -> error
    end
  end

  def parse(_other), do: {:error, "a list of directories is expected"}

  @doc """
  Stored entries as they are read back (PROJ-60): an entry that is not the
  absolute path of a directory is dropped, so a list a hand-edited file wrote
  wrongly names nothing rather than reaching a jail.
  """
  @spec clean(term()) :: [entry()]
  def clean(entries) when is_list(entries) do
    Enum.flat_map(entries, fn
      %{path: path, ro: ro} when is_binary(path) ->
        if String.starts_with?(path, "/"), do: [%{path: path, ro: ro == true}], else: []

      _other ->
        []
    end)
  end

  def clean(_other), do: []

  defp line(entry) when is_binary(entry), do: String.trim(entry)
  defp line(_entry), do: ""

  # PROJ-61, PROJ-62: one line of the field, as an entry or as the reason it is
  # not one. The path stored is its real location (WS-5), which is the path the
  # jail binds (ISOL-3, PROJ-61).
  defp entry(raw) do
    with {:ok, path} <- expand(raw),
         {:ok, real} <- real(path),
         :ok <- allowed(raw, real),
         :ok <- directory(raw, real) do
      {:ok, %{path: real, ro: read_only?(raw)}}
    end
  end

  defp read_only?(raw), do: String.starts_with?(raw, "ro:")

  # PROJ-61: `~` is expanded, and what is left has to be a path of its own — a
  # relative one is refused rather than read against the server's own directory.
  defp expand(raw) do
    path =
      if read_only?(raw) do
        raw |> String.replace_prefix("ro:", "") |> String.trim()
      else
        raw
      end

    if String.starts_with?(path, "/") or String.starts_with?(path, "~") do
      {:ok, Path.expand(path)}
    else
      {:error, "#{raw} is not an absolute path: write one starting with / or ~."}
    end
  end

  defp real(path) do
    case Workspace.real_location(path) do
      :unresolvable -> {:error, "#{path} goes through more symlinks than can be followed."}
      real -> {:ok, real}
    end
  end

  defp directory(raw, real) do
    case File.stat(real) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, _other} -> {:error, "#{raw} is not a directory."}
      {:error, _reason} -> {:error, "#{raw} is not a directory that exists."}
    end
  end

  # PROJ-62, ISOL-4, ISOL-5: Elia's own data and the settings database stay out
  # of every jail, so neither they nor a directory that holds them is bound.
  defp allowed(raw, real) do
    if Enum.any?(kept_out(), &overlaps?(real, &1)) do
      {:error, "#{raw} is Elia's own data, or holds it, and no jail binds that."}
    else
      :ok
    end
  end

  defp kept_out do
    [Workspace.data_dir(), Settings.path()]
    |> Enum.map(fn path ->
      case Workspace.real_location(path) do
        :unresolvable -> Path.expand(path)
        real -> real
      end
    end)
  end

  defp overlaps?(real, kept), do: real == kept or inside?(real, kept) or inside?(kept, real)
  defp inside?(path, dir), do: String.starts_with?(path, dir <> "/")
end
