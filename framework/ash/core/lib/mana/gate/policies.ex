defmodule Mana.Gate.Policies do
  @moduledoc """
  Introspects Ash domains and resources to enforce:
  1. Every resource declares `Ash.Policy.Authorizer` with at least one policy.
  2. Credential/secret attributes are `sensitive?: true`, never `public?: true`,
     and never exported by `Mana.Privacy`.
  """

  @compile {:no_warn_undefined, [Ash.Policy.Info]}

  @default_secret_pattern ~r/(^|_)(password|hashed_password|secret|token|access_token|refresh_token|provider_token|api_key|private_key|webhook_secret|credit_card|cvv)$/i
  @safe_suffixes ~w(_id _at _count _type _kind _status _version _used _hash_version)

  @doc "Checks policies and secret attribute barriers across `domains`."
  def check(domains, opts \\ []) do
    allow_unpolicied = MapSet.new(Keyword.get(opts, :allow_unpolicied_resources, []))
    allow_public = MapSet.new(Keyword.get(opts, :allow_public_attributes, []))
    secret_regex = Keyword.get(opts, :secret_pattern, @default_secret_pattern)

    resources =
      for domain <- domains,
          resource <- Ash.Domain.Info.resources(domain),
          do: {domain, resource}

    policy_findings =
      Enum.flat_map(resources, fn {_domain, resource} ->
        check_policies(resource, allow_unpolicied)
      end)

    secret_findings =
      Enum.flat_map(resources, fn {_domain, resource} ->
        check_secrets(resource, allow_public, secret_regex)
      end)

    summaries = Enum.map(resources, &summarize_resource/1)
    {summaries, policy_findings, secret_findings}
  end

  defp check_policies(resource, allow_unpolicied) do
    if MapSet.member?(allow_unpolicied, resource) do
      []
    else
      authorizers = Ash.Resource.Info.authorizers(resource)
      has_authorizer? = Ash.Policy.Authorizer in authorizers

      cond do
        not has_authorizer? ->
          [
            policy_finding(
              resource,
              "missing_authorizer",
              "does not declare Ash.Policy.Authorizer"
            )
          ]

        policies_empty?(resource) ->
          [
            policy_finding(
              resource,
              "missing_policies",
              "declares Ash.Policy.Authorizer with zero policies"
            )
          ]

        true ->
          []
      end
    end
  end

  defp policies_empty?(resource) do
    if Code.ensure_loaded?(Ash.Policy.Info) do
      Ash.Policy.Info.policies(resource) == []
    else
      false
    end
  end

  defp policy_finding(resource, code, detail) do
    %{
      judge: :ash_policies,
      severity: :error,
      code: code,
      location: inspect(resource),
      message: "Resource #{inspect(resource)} #{detail}"
    }
  end

  defp check_secrets(resource, allow_public, secret_regex) do
    exported = privacy_exports(resource)

    for attr <- Ash.Resource.Info.attributes(resource),
        secret_attribute?(attr.name, secret_regex),
        not MapSet.member?(allow_public, {resource, attr.name}),
        finding <- attribute_secret_findings(resource, attr, exported) do
      finding
    end
  end

  defp attribute_secret_findings(resource, attr, exported) do
    []
    |> maybe_add(
      attr.public?,
      secret_finding(resource, attr.name, "public_secret_attribute", "is marked public?: true")
    )
    |> maybe_add(
      not attr.sensitive?,
      secret_finding(
        resource,
        attr.name,
        "unsensitive_secret_attribute",
        "is missing sensitive?: true"
      )
    )
    |> maybe_add(
      MapSet.member?(exported, attr.name),
      secret_finding(
        resource,
        attr.name,
        "exported_secret_attribute",
        "appears in privacy.export"
      )
    )
  end

  defp maybe_add(list, true, item), do: [item | list]
  defp maybe_add(list, false, _item), do: list

  defp secret_finding(resource, attr_name, code, detail) do
    %{
      judge: :pii_secrets,
      severity: :error,
      code: code,
      location: "#{inspect(resource)}.#{attr_name}",
      message: "Sensitive attribute #{inspect(resource)}.#{attr_name} #{detail}"
    }
  end

  defp secret_attribute?(name, regex) do
    text = Atom.to_string(name)

    not Enum.any?(@safe_suffixes, &String.ends_with?(text, &1)) and
      Regex.match?(regex, text)
  end

  defp privacy_exports(resource) do
    if Mana.Resource in Spark.extensions(resource) do
      case Mana.Resource.Info.privacy_export(resource) do
        {:ok, fields} when is_list(fields) -> MapSet.new(fields)
        fields when is_list(fields) -> MapSet.new(fields)
        _ -> MapSet.new()
      end
    else
      MapSet.new()
    end
  end

  defp summarize_resource({domain, resource}) do
    actions =
      resource
      |> Ash.Resource.Info.actions()
      |> Enum.map(fn action ->
        %{
          name: Atom.to_string(action.name),
          type: Atom.to_string(action.type),
          public:
            Mana.Resource in Spark.extensions(resource) and
              Mana.Resource.Info.public?(resource, action.name)
        }
      end)

    %{
      domain: inspect(domain),
      resource: inspect(resource),
      authorizers: Enum.map(Ash.Resource.Info.authorizers(resource), &inspect/1),
      actions: actions
    }
  end
end
