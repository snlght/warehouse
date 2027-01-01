defmodule RocksDBSmokeTest do
  use ExUnit.Case, async: false

  setup do
    {:ok, _} = Application.ensure_all_started(:rocksdb)

    path =
      Path.join(
        System.tmp_dir!(),
        "rocks-test" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

     on_exit(fn -> File.rm_rf!(path) end)

     %{path: String.to_charlist(path)}
  end

  test "data persists after reopening database", %{path: path} do
    assert {:ok, db} = :rocksdb.open(path, [{:create_if_missing, true}])

    try do
      assert :ok = :rocksdb.put(db, "key", "value", [{:sync, true}])
      assert {:ok, "value"} = :rocksdb.get(db, "key", [])
    after
      :rocksdb.close(db)
    end

    assert {:ok, db} = :rocksdb.open(path, [])

    try do
      assert {:ok, "value"} = :rocksdb.get(db, "key", [])
    after
      :rocksdb.close(db)
    end
  end
end

