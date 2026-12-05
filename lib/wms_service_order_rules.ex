defmodule WMS.ServiceOrderRules do
  def next_status("Init"), do: {:ok, "Diagnostic"}
  def next_status("Diagnostic"), do: {:ok, "Repair"}
  def next_status("Repair"), do: {:ok, "Testing"}
  def next_status("Testing"), do: {:ok, "Ready"}
  def next_status("Ready"), do: {:ok, "Completed"}

  def next_status(status) do
    {:error, {:invalid_service_order_status, status}}
  end

  def transition_effects("Repair") do
    %{
      weapon_status: "repair",
      event: {"service_started", "started"}
    }
  end

  def transition_effects("Ready") do
    %{
      weapon_status: "active",
      event: {"service_completed", "completed"}
    }
  end

  def transition_effects(_status) do
    %{
      weapon_status: nil,
      event: nil
    }
  end
end
