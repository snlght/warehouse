defmodule WMS.ServiceOrderCoordinator do
  require EXO
  use GenServer

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts), do: {:ok, %{}}

  def create(command_id, fields) do
    GenServer.call(__MODULE__, {:create, command_id, fields})
  end

  def advance_status(service_order_id) do
    GenServer.call(__MODULE__, {:advance_status, service_order_id})
  end

  def advance_status(service_order_id, actor) do
    GenServer.call(__MODULE__, {:advance_status, service_order_id, actor})
  end

  def create_weapon_event(fields) do
    GenServer.call(__MODULE__, {:create_weapon_event, fields})
  end

  def void(command_id, reason, actor) do
    GenServer.call(__MODULE__, {:void, command_id, reason, actor})
  end

  @impl true
  def handle_call({:create_weapon_event, fields}, _from, state) do
    case WMS.WeaponEventRules.prepare(fields) do
      {:ok, event} ->
        case persist_weapon_event(event) do
          :ok ->
            {:reply, {:ok, event}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:advance_status, service_order_id, actor}, _from, state) do
    case prepare_status_transition(service_order_id) do
      {:ok, order, updated_order, updated_weapon, "Repair", effects} ->
        case prepare_transition_event(order, effects, actor) do
          {:ok, event} ->
            case persist_transition(updated_order, updated_weapon, event) do
              :ok ->
                {:reply, {:ok, :updated, "Repair", effects}, state}

              {:error, reason} ->
                {:reply, {:error, reason}, state}
            end

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:ok, _order, _updated_order, _updated_weapon, new_status, _effects} ->
        {:reply, {:error, {:transition_not_implemented, new_status}}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:advance_status, service_order_id}, _from, state) do
    case prepare_status_transition(service_order_id) do
      {:ok, _order, updated_order, _updated_weapon, "Diagnostic", effects} ->
        case persist_order(updated_order) do
          :ok ->
            {:reply, {:ok, :updated, "Diagnostic", effects}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:ok, _order, _updated_order, _updated_weapon, new_status, _effects} ->
        {:reply, {:error, {:transition_not_implemented, new_status}}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:void, command_id, reason, actor}, _from, state) do
    case WMS.IdempotencyStorage.get(:service_order, command_id) do
      {:ok, business_number} ->
        case WMS.ServiceEventRules.get_service_order(business_number) do
          {:ok, _order} ->
            {:reply, {:error, {:service_order_exists, business_number}}, state}

          {:error, _reason} ->
            case void_number(business_number, reason, actor) do
              :ok ->
                {:reply, {:ok, business_number}, state}

              {:error, reason} ->
                {:reply, {:error, reason}, state}
            end
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:create, command_id, fields}, _from, state) do
    case WMS.IdempotencyStorage.get(:service_order, command_id) do
      {:ok, business_number} ->
        case WMS.ServiceEventRules.get_service_order(business_number) do
          {:ok, order} ->
            {:reply, {:ok, :existing, order}, state}

          {:error, _reason} ->
            case WMS.BusinessNumberStorage.get_record(:service_order, business_number) do
              {:ok, record} ->
                case EXO.wms_business_number(record, :status) do
                  "pending" ->
                    case create_reserved_order(business_number, fields) do
                      {:ok, order} ->
                        {:reply, {:ok, :created, order}, state}

                      {:error, reason} ->
                        {:reply, {:error, reason}, state}
                    end

                  "committed" ->
                    {:reply, {:error, {:committed_order_missing, business_number}}, state}

                  "void" ->
                    {:reply, {:error, {:void_business_number, business_number}}, state}

                  status ->
                    {:reply, {:error, {:unknown_number_status, status}}, state}
                end

              {:error, reason} ->
                {:reply, {:error, reason}, state}
            end
        end

      {:error, :not_found} ->
        case WMS.BusinessNumber.service_order_candidate() do
          {:ok, number, business_number} ->
            case reserve_number(command_id, number, business_number) do
              :ok ->
                case create_reserved_order(business_number, fields) do
                  {:ok, order} ->
                    {:reply, {:ok, :created, order}, state}

                  {:error, reason} ->
                    {:reply, {:error, reason}, state}
                end

              {:error, reason} ->
                {:reply, {:error, reason}, state}
            end

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp build_order(business_number, fields) do
    EXO.wms_service_order(
      id: business_number,
      weapon: fields.weapon,
      reason: fields.reason,
      received_by: fields.received_by,
      service_status: "Init",
      result: ""
    )
  end

  defp prepare_transition_event(order, effects, actor) do
    {event_type, event_status} = effects.event

    weapon_id = EXO.wms_service_order(order, :weapon)
    service_order_id = EXO.wms_service_order(order, :id)

    fields = %{
      weapon: weapon_id,
      event_type: event_type,
      event_status: event_status,
      actor: actor,
      source_type: "service_order",
      source_id: service_order_id,
      related_service_order: service_order_id
    }

    WMS.WeaponEventRules.prepare(fields)
  end

  defp reserve_number(command_id, number, business_number) do
    {:ok, batch} = :rocksdb.batch()
    db = :kvs_rocks.ref()

    try do
      idempotency_key = WMS.IdempotencyStorage.key(:service_order, command_id)

      idempotency_value = :erlang.term_to_binary(business_number)

      :rocksdb.batch_put(
        batch,
        idempotency_key,
        idempotency_value
      )

      record =
        WMS.BusinessNumberRules.build_pending(
          "service_order",
          number,
          business_number,
          command_id
        )

      record_key =
        WMS.BusinessNumberStorage.record_key(
          :service_order,
          business_number
        )

      record_value = :erlang.term_to_binary(record)

      :rocksdb.batch_put(
        batch,
        record_key,
        record_value
      )

      counter_key = WMS.BusinessNumberStorage.key(:service_order)

      counter_value = :erlang.term_to_binary(number)

      :rocksdb.batch_put(
        batch,
        counter_key,
        counter_value
      )

      :rocksdb.write_batch(db, batch, [{:sync, true}])
    after
      :rocksdb.release_batch(batch)
    end
  end

  defp commit_number(business_number, target_id) do
    with {:ok, record} <-
           WMS.BusinessNumberStorage.get_record(:service_order, business_number),
         {:ok, committed} <-
           WMS.BusinessNumberRules.commit(record, target_id),
         :ok <-
           WMS.BusinessNumberStorage.put_record(
             :service_order,
             business_number,
             committed
           ) do
      :ok
    end
  end

  defp void_number(business_number, reason, actor) do
    with {:ok, record} <-
           WMS.BusinessNumberStorage.get_record(:service_order, business_number),
         {:ok, voided} <-
           WMS.BusinessNumberRules.void(record, reason, actor),
         :ok <-
           WMS.BusinessNumberStorage.put_record(
             :service_order,
             business_number,
             voided
           ) do
      :ok
    end
  end

  defp persist_order(order) do
    business_number = EXO.wms_service_order(order, :id)

    case :kvs.append(order, ~c"/wms/service_orders") do
      ^business_number ->
        :ok

      result ->
        {:error, {:service_order_write_failed, result}}
    end
  end

  defp validate_transition(order, "Diagnostic", "Repair") do
    order
    |> EXO.wms_service_order(:id)
    |> WMS.DiagnosisRules.ensure_repairable()
  end

  defp validate_transition(_order, _current_status, _new_status), do: :ok

  defp prepare_status_transition(service_order_id) do
    with {:ok, order} <-
           WMS.ServiceEventRules.get_service_order(service_order_id),
         current_status =
           order
           |> EXO.wms_service_order(:service_status)
           |> :nitro.to_binary(),
         {:ok, new_status} <-
           WMS.ServiceOrderRules.next_status(current_status),
         :ok <-
           validate_transition(order, current_status, new_status),
         effects = WMS.ServiceOrderRules.transition_effects(new_status),
         {:ok, updated_weapon} <- prepare_weapon_update(order, effects) do
      updated_order =
        order
        |> EXO.wms_service_order(service_status: new_status)

      {:ok, order, updated_order, updated_weapon, new_status, effects}
    end
  end

  defp add_transition_order(batch, updated_order) do
    id = EXO.wms_service_order(updated_order, :id)

    key =
      :kvs_rocks.key(
        ~c"/wms/service_orders",
        id
      )

    value = :erlang.term_to_binary(updated_order)

    :rocksdb.batch_put(batch, key, value)
  end

  defp add_transition_weapon(batch, updated_weapon) do
    id = EXO.wms_weapon(updated_weapon, :id)

    key =
      :kvs_rocks.key(
        ~c"/wms/weapons",
        id
      )

    value = :erlang.term_to_binary(updated_weapon)

    :rocksdb.batch_put(batch, key, value)
  end

  defp add_transition_event(batch, event) do
    id = EXO.wms_weapon_event(event, :id)

    key =
      :kvs_rocks.key(
        ~c"/wms/weapon_events",
        id
      )

    value = :erlang.term_to_binary(event)

    :rocksdb.batch_put(batch, key, value)
  end

  defp add_transition_writer(batch, writer, event) do
    count = elem(writer, 2)

    event_id = EXO.wms_weapon_event(event, :id)

    feed_key = :kvs_rocks.key(~c"/wms/weapon_events")

    new_cache = {:wms_weapon_event, event_id, feed_key}

    updated_writer =
      writer
      |> put_elem(2, count + 1)
      |> put_elem(3, new_cache)

    key = :kvs_rocks.key(writer)

    value = :erlang.term_to_binary(updated_writer)

    :rocksdb.batch_put(batch, key, value)
  end

  defp get_weapon_event_writer do
    feed = ~c"/wms/weapon_events"

    case :kvs.get(:writer, feed) do
      {:ok, writer} ->
        {:ok, writer}

      {:error, :not_found} ->
        {:error, {:writer, feed, 0, [], [], []}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp persist_transition(updated_order, updated_weapon, event) do
    with {:ok, writer} <- get_weapon_event_writer(),
         {:ok, batch} <- :rocksdb.batch() do
      try do
        with :ok <- add_transition_order(batch, updated_order),
             :ok <- add_transition_weapon(batch, updated_weapon),
             :ok <- add_transition_event(batch, event),
             :ok <- add_transition_writer(batch, writer, event) do
          :rocksdb.write_batch(:kvs_rocks.ref(), batch, [{:sync, true}])
        end
      after
        :rocksdb.release_batch(batch)
      end
    end
  end

  defp persist_weapon_event(event) do
    with {:ok, writer} <- get_weapon_event_writer(),
         {:ok, batch} <-
           :rocksdb.batch() do
      try do
        with :ok <- add_transition_event(batch, event),
             :ok <- add_transition_writer(batch, writer, event) do
          :rocksdb.write_batch(:kvs_rocks.ref(), batch, [{:sync, true}])
        end
      after
        :rocksdb.release_batch(batch)
      end
    end
  end

  defp prepare_weapon_update(order, effects) do
    case effects.weapon_status do
      nil ->
        {:ok, nil}

      new_weapon_status ->
        wanted_id =
          order
          |> EXO.wms_service_order(:weapon)
          |> String.to_charlist()

        case :kvs.get(~c"/wms/weapons", wanted_id) do
          {:ok, weapon} ->
            updated_weapon =
              weapon
              |> EXO.wms_weapon(status: new_weapon_status)

            {:ok, updated_weapon}

          {:error, :not_found} ->
            {:error, :weapon_not_found}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp create_reserved_order(business_number, fields) do
    order = build_order(business_number, fields)

    with :ok <- persist_order(order),
         :ok <- commit_number(business_number, business_number) do
      {:ok, order}
    end
  end
end
