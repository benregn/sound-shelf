defmodule SoundShelf.Yoto.Append.TargetTest do
  @moduledoc """
  The authorization matrix of an append target: ownership membership,
  deleted flag, detail read answers and the frozen owner identity.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Yoto.Append.Target

  @owner "auth0|owner"
  @mine [%{card_id: "hyR7v", title: "Bedtime Stories"}, %{card_id: "3JJ14", title: "Other"}]

  defp detail(overrides) do
    {:ok,
     Map.merge(
       %{
         "cardId" => "hyR7v",
         "title" => "Bedtime Stories",
         "content" => %{"chapters" => []},
         "metadata" => %{},
         "userId" => @owner
       },
       overrides
     )}
  end

  describe "authorize/4" do
    test "an owned, readable, undeleted target with the frozen owner is authorized" do
      assert :ok = Target.authorize("hyR7v", @mine, detail(%{}), @owner)
      assert :ok = Target.authorize("hyR7v", @mine, detail(%{}), nil)
    end

    test "a missing detail answer refuses as missing" do
      assert {:error, :target_missing} =
               Target.authorize("ZZZZ1", @mine, {:error, :not_found}, nil)
    end

    test "a forbidden detail answer refuses as foreign" do
      assert {:error, :target_foreign} =
               Target.authorize("37KwQ", @mine, {:error, :forbidden}, nil)
    end

    test "a deleted target refuses as deleted even while detail stays readable" do
      mine_with_deleted = [%{card_id: "hyR7v", title: "Bedtime Stories"}]

      assert {:error, :target_deleted} =
               Target.authorize("hyR7v", mine_with_deleted, detail(%{"deleted" => true}), nil)
    end

    test "absence from the owned listing refuses as foreign however readable the detail" do
      assert {:error, :target_foreign} = Target.authorize("hyR7v", [], detail(%{}), nil)

      other_mine = [%{card_id: "3JJ14", title: "Other"}]
      assert {:error, :target_foreign} = Target.authorize("hyR7v", other_mine, detail(%{}), nil)
    end

    test "a changed owner identity refuses even when every other check passes" do
      assert {:error, :target_owner_changed} =
               Target.authorize("hyR7v", @mine, detail(%{"userId" => "auth0|other"}), @owner)
    end

    test "the frozen comparison never authorizes a missing owner identity" do
      assert {:error, :target_owner_changed} =
               Target.authorize("hyR7v", @mine, detail(%{"userId" => nil}), @owner)
    end

    test "an unexpected detail error fails closed as unproven ownership" do
      assert {:error, :target_foreign} =
               Target.authorize("hyR7v", @mine, {:error, :timeout}, nil)
    end

    test "detail refusal wins over membership and owner checks" do
      assert {:error, :target_missing} =
               Target.authorize("hyR7v", @mine, {:error, :not_found}, "auth0|other")
    end
  end

  describe "owner/1" do
    test "extracts the provider identity of the card" do
      assert {:ok, @owner} = Target.owner(%{"userId" => @owner})
    end

    test "missing, empty and malformed identities are unreadable" do
      assert {:error, :target_shape} = Target.owner(%{})
      assert {:error, :target_shape} = Target.owner(%{"userId" => ""})
      assert {:error, :target_shape} = Target.owner(%{"userId" => nil})
      assert {:error, :target_shape} = Target.owner(%{"userId" => 42})
    end
  end
end
