defmodule ImagePipeServer.Stats.DiskTest do
  use ExUnit.Case, async: true

  alias ImagePipeServer.Stats.Disk

  @moduletag :tmp_dir

  @df_output """
  Filesystem 1024-blocks Used Available Capacity Mounted on
  /dev/disk1 1000 400 600 40% /cache root
  """

  @inodes_output """
  Filesystem Inodes IUsed IFree IUse% Mounted on
  /dev/disk1 500 120 380 24% /cache root
  """

  # A `df` stand-in that answers as the `mode` file says: `ok` prints
  # `@df_output`, or the `inodes` file when asked for inodes, `warn` also
  # prints a warning to stderr, `fail` exits 1, and `hang` waits until a
  # `release` file exists, then answers `ok`. A missing `inodes` file fails
  # the inode read alone. The first `df` runs as the process starts, in the
  # mode the test's `:mode` tag gives and with the inode output its
  # `:inodes` tag gives, and setup waits for it unless it hangs.
  setup %{tmp_dir: dir} = context do
    mode = Map.get(context, :mode, "ok")
    File.write!(Path.join(dir, "output"), @df_output)

    case Map.get(context, :inodes, @inodes_output) do
      nil -> :ok
      inodes -> File.write!(Path.join(dir, "inodes"), inodes)
    end

    File.write!(Path.join(dir, "mode"), mode)
    df = Path.join(dir, "df")

    File.write!(df, """
    #!/bin/sh
    dir=#{dir}
    echo "$@" >> "$dir/calls"
    if [ "$(cat "$dir/mode")" = hang ]; then
      while [ ! -e "$dir/release" ]; do sleep 0.01; done
    fi
    [ "$(cat "$dir/mode")" = fail ] && exit 1
    if [ "$1" = -Pi ]; then cat "$dir/inodes" || exit 1; else cat "$dir/output"; fi
    [ "$(cat "$dir/mode")" = warn ] && echo "df: /other: Permission denied" >&2
    exit 0
    """)

    File.chmod!(df, 0o755)
    on_exit(fn -> File.touch!(Path.join(dir, "release")) end)

    name = Module.concat(__MODULE__, "D#{System.unique_integer([:positive])}")
    root = Path.join(dir, "cache root")
    pid = start_supervised!({Disk, name: name, roots: [root], command: df, interval: :infinity})
    if mode != "hang", do: wait(pid, Map.fetch!(:sys.get_state(pid).running, root))

    %{dir: dir, name: name, root: root, pid: pid}
  end

  @sizes %{disk_free_bytes: 600 * 1024, disk_total_bytes: 1000 * 1024}
  @inodes %{disk_inodes_free: 380, disk_inodes_total: 500}
  @no_inodes %{disk_inodes_free: nil, disk_inodes_total: nil}

  @tag mode: "hang"
  test "reports nothing before the first df ends", %{name: name, root: root} do
    assert Disk.read(name, root) == %{
             disk_free_bytes: nil,
             disk_total_bytes: nil,
             disk_inodes_free: nil,
             disk_inodes_total: nil,
             disk_age_seconds: nil
           }
  end

  test "reports the sizes and inodes the last df read, with their age", %{
    name: name,
    root: root,
    pid: pid
  } do
    assert Disk.read(name, root) ==
             @sizes |> Map.merge(@inodes) |> Map.put(:disk_age_seconds, 0)

    assert all_calls(pid) == ["-kP -- " <> root, "-Pi -- " <> root]
  end

  @tag mode: "warn"
  test "reads the inodes when df also prints a warning", %{name: name, root: root} do
    assert Map.take(Disk.read(name, root), Map.keys(@inodes)) == @inodes
  end

  @tag inodes: """
       Filesystem              Inodes      Used Available Use% Mounted on
       /dev/mapper/vg-cache      65536        12     65524   0% /var/cache
       """
  test "reads the inodes BusyBox df prints", %{name: name, root: root} do
    assert %{disk_inodes_free: 65_524, disk_inodes_total: 65_536} = Disk.read(name, root)
  end

  @tag inodes: """
       Filesystem   1024-blocks      Used Available Capacity iused      ifree %iused  Mounted on
       /dev/disk3s5   971094180 428014064 485293380    47% 4405339 4852933800    0%   /System/Volumes/Data
       """
  test "reads the inodes BSD df prints", %{name: name, root: root} do
    assert %{disk_inodes_free: 4_852_933_800, disk_inodes_total: 4_857_339_139} =
             Disk.read(name, root)
  end

  @tag inodes: """
       Filesystem Inodes IUsed IFree IUse% Mounted on
       //nas/my share 1000 250 750 25% /mnt/cache root
       """
  test "reads the inodes of a filesystem and mount point with spaces", %{name: name, root: root} do
    assert %{disk_inodes_free: 750, disk_inodes_total: 1000} = Disk.read(name, root)
  end

  for {label, line} <- [
        {"0 inodes with a dash", "/dev/sda1 0 0 0 - /cache"},
        {"0 inodes", "/dev/sda1 0 0 0 0% /cache"},
        {"dashes", "/dev/sda1 - - - - /cache"}
      ] do
    @tag inodes: "Filesystem Inodes IUsed IFree IUse% Mounted on\n#{line}\n"
    test "reports no inodes for a filesystem that prints #{label}", %{name: name, root: root} do
      assert Disk.read(name, root) ==
               @sizes |> Map.merge(@no_inodes) |> Map.put(:disk_age_seconds, 0)
    end
  end

  @tag inodes: nil
  test "reports the sizes without inodes when the df for inodes fails", %{
    name: name,
    root: root
  } do
    assert Disk.read(name, root) ==
             @sizes |> Map.merge(@no_inodes) |> Map.put(:disk_age_seconds, 0)
  end

  test "a read without inodes drops the earlier ones", %{
    name: name,
    root: root,
    dir: dir,
    pid: pid
  } do
    File.write!(Path.join(dir, "inodes"), "nonsense\n")
    refresh_and_wait(pid, root)

    assert Map.take(Disk.read(name, root), Map.keys(@no_inodes)) == @no_inodes
  end

  test "overlapping reads all get the sizes", %{name: name, root: root} do
    reads =
      1..8
      |> Task.async_stream(fn _ -> Disk.read(name, root) end, max_concurrency: 8)
      |> Enum.map(fn {:ok, read} -> read end)

    assert Enum.all?(reads, &(Map.take(&1, [:disk_free_bytes, :disk_total_bytes]) == @sizes))
  end

  test "a failed df keeps the last good sizes", %{name: name, root: root, dir: dir, pid: pid} do
    File.write!(Path.join(dir, "mode"), "fail")
    refresh_and_wait(pid, root)

    assert Map.take(Disk.read(name, root), [:disk_free_bytes, :disk_total_bytes]) == @sizes
    assert length(calls(pid)) == 2
  end

  @tag mode: "warn"
  test "reads the sizes when df also prints a warning", %{name: name, root: root} do
    assert Map.take(Disk.read(name, root), [:disk_free_bytes, :disk_total_bytes]) == @sizes
  end

  test "unreadable df output keeps the last good sizes", %{
    name: name,
    root: root,
    dir: dir,
    pid: pid
  } do
    File.write!(Path.join(dir, "output"), "nonsense\n")
    refresh_and_wait(pid, root)

    assert Map.take(Disk.read(name, root), [:disk_free_bytes, :disk_total_bytes]) == @sizes
  end

  test "a slow df keeps the last good sizes and starts no other for its root", %{
    name: name,
    root: root,
    dir: dir,
    pid: pid
  } do
    File.write!(Path.join(dir, "mode"), "hang")
    worker = refresh(pid, root)

    assert Map.take(Disk.read(name, root), [:disk_free_bytes, :disk_total_bytes]) == @sizes

    assert refresh(pid, root) == worker

    File.write!(Path.join(dir, "output"), String.replace(@df_output, "600", "500"))
    File.touch!(Path.join(dir, "release"))
    wait(pid, worker)

    assert Disk.read(name, root).disk_free_bytes == 500 * 1024
    assert length(calls(pid)) == 2
  end

  # Sends the timer's message and returns the `df` worker for `root`. The
  # state is read right after the refresh, before that worker can end.
  defp refresh(pid, root) do
    send(pid, :refresh)
    Map.fetch!(:sys.get_state(pid).running, root)
  end

  defp refresh_and_wait(pid, root), do: wait(pid, refresh(pid, root))

  defp wait(pid, worker) do
    ref = Process.monitor(worker)
    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 5_000
    _ = :sys.get_state(pid)
  end

  # The `df` runs for sizes. Each that succeeds is followed by one for inodes.
  defp calls(pid), do: Enum.filter(all_calls(pid), &String.starts_with?(&1, "-kP "))

  defp all_calls(pid) do
    %{command: df} = :sys.get_state(pid)
    df |> Path.dirname() |> Path.join("calls") |> File.read!() |> String.split("\n", trim: true)
  end
end
