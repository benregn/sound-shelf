defmodule SoundShelf.YotoCredentialFixture do
  @moduledoc "Test-only embedded AshCloak integration; no production table or resource."
  use Ash.Resource,
    domain: SoundShelf.Yoto,
    data_layer: :embedded,
    extensions: [AshCloak]

  cloak do
    vault(SoundShelf.Yoto.Vault)
    attributes([:tokens])
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:tokens]
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :tokens, :map do
      allow_nil? false
      sensitive? true
      public? false
    end
  end
end
