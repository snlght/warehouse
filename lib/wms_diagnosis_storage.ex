defmodule WMS.DiagnosisStorage do
  def key(service_order_id) do
    "wms:diagnosis:by_service_order:" <> service_order_id
  end

  def get_diagnosis_id(service_order_id) do
    db = :kvs_rocks.ref()
    index_key = key(service_order_id)

    case :rocksdb.get(db, index_key, []) do
      {:ok, value} ->
        {:ok, :erlang.binary_to_term(value)}

      :not_found ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def put_diagnosis_id() do

  end
end
