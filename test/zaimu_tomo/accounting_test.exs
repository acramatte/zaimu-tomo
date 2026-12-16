defmodule ZaimuTomo.AccountingTest do
  use ZaimuTomo.DataCase
  use ExUnitProperties

  import Ecto.Query, warn: false
  import ZaimuTomo.AccountsFixtures
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounting.JournalEntry
  alias ZaimuTomo.Accounts
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Review
  alias ZaimuTomo.Review.EventLog

  describe "post_entry/6" do
    test "posts an entry with need or want classification" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:ok, updated} =
               Accounting.post_entry(entry, user.id, "Utilities", "need", "Minimum living cost")

      assert updated.status == "posted"
      assert updated.category == "Utilities"
      assert updated.need_or_want == "need"
      assert updated.notes == "Minimum living cost"

      assert %EventLog{metadata: %{"category" => "Utilities", "need_or_want" => "need"}} =
               Repo.get_by(EventLog,
                 event_type: "journal_entry_posted",
                 invoice_id: to_string(entry.id),
                 user_id: user.id
               )
    end

    test "rejects posting without need or want classification" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:error, changeset} = Accounting.post_entry(entry, user.id, "Utilities", nil)
      assert %{need_or_want: ["can't be blank"]} = errors_on(changeset)
    end

    test "books a mandatory charge and records it in the posting event" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:ok, updated} =
               Accounting.post_entry(
                 entry,
                 user.id,
                 "Insurance",
                 "need",
                 nil,
                 %{},
                 "health_basic"
               )

      assert updated.mandatory_kind == "health_basic"

      assert %EventLog{metadata: %{"mandatory_kind" => "health_basic"}} =
               Repo.get_by(EventLog,
                 event_type: "journal_entry_posted",
                 invoice_id: to_string(entry.id)
               )

      # The event recorded the charge, so the posted entry keeps it.
      assert {:error, changeset} =
               updated
               |> JournalEntry.changeset_for_categorize(%{mandatory_kind: nil})
               |> Repo.update()

      assert %{mandatory_kind: ["cannot change once posted"]} = errors_on(changeset)
      assert Repo.reload!(updated).mandatory_kind == "health_basic"
    end

    test "rejects an unknown mandatory charge" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:error, changeset} =
               Accounting.post_entry(entry, user.id, "Insurance", "need", nil, %{}, "pillar_3a")

      assert %{mandatory_kind: ["is invalid"]} = errors_on(changeset)
    end

    test "rejects unsupported need or want values" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:error, changeset} = Accounting.post_entry(entry, user.id, "Utilities", "maybe")
      assert %{need_or_want: ["is invalid"]} = errors_on(changeset)
    end

    test "records a tax deduction claim separately from the journal entry" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:ok, updated} =
               Accounting.post_entry(entry, user.id, "Software", "need", nil, %{
                 "status" => "candidate"
               })

      assert updated.tax_deduction_claim.status == "candidate"
      assert updated.tax_deduction_claim.tax_year == 2026
      assert updated.tax_deduction_claim.deductible_amount_cents == entry.amount_cents

      assert %EventLog{metadata: %{"tax_deduction_status" => "candidate"}} =
               Repo.get_by(EventLog,
                 event_type: "journal_entry_posted",
                 invoice_id: to_string(entry.id),
                 user_id: user.id
               )
    end

    test "database prevents deletion of a journal entry with its tax deduction claim" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:error, changeset} =
               entry
               |> Ecto.Changeset.change()
               |> Ecto.Changeset.foreign_key_constraint(:id,
                 name: :tax_deduction_claims_journal_entry_id_fkey,
                 message: "cannot be deleted while its tax deduction claim exists"
               )
               |> Repo.delete()

      assert %{id: ["cannot be deleted while its tax deduction claim exists"]} =
               errors_on(changeset)

      assert %JournalEntry{id: journal_entry_id} = Repo.get(JournalEntry, entry.id)
      assert journal_entry_id == entry.id
    end

    test "sets the deductible amount to zero for an entry marked not deductible" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      assert {:ok, updated} =
               Accounting.post_entry(entry, user.id, "Software", "need", nil, %{
                 status: "not_deductible"
               })

      assert updated.tax_deduction_claim.status == "not_deductible"
      assert updated.tax_deduction_claim.deductible_amount_cents == 0
    end

    test "posts once: a second call cannot rebook the entry or reset its filed claim" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      uncategorized = create_entry(scope, user)

      {:ok, posted} =
        Accounting.post_entry(uncategorized, user.id, "Office", "need", nil, %{
          "status" => "candidate"
        })

      {:ok, _claimed} =
        Accounting.revise_tax_deduction_claim(scope, posted, %{
          "status" => "claimed",
          "tax_return_reference" => "RETURN-2026"
        })

      # A stale tab still holds the entry as it was before posting.
      assert {:error, :already_posted} =
               Accounting.post_entry(uncategorized, user.id, "Travel", "want", nil, %{
                 "status" => "undecided"
               })

      assert {:ok, entry} = Accounting.get_journal_entry(posted.id, user.id)
      assert {entry.category, entry.need_or_want} == {"Office", "need"}
      assert entry.tax_deduction_claim.status == "claimed"
      assert entry.tax_deduction_claim.tax_return_reference == "RETURN-2026"
      assert entry.tax_deduction_claim.deductible_amount_cents == entry.amount_cents

      assert [_only_posting] =
               Repo.all(
                 from e in EventLog,
                   where:
                     e.event_type == "journal_entry_posted" and
                       e.invoice_id == ^to_string(entry.id)
               )
    end

    test "takes a draft tax treatment only" do
      user = user_fixture()
      entry = create_entry(user_scope_fixture(user), user)

      assert {:error, changeset} =
               Accounting.post_entry(entry, user.id, "Software", "need", nil, %{
                 "status" => "claimed",
                 "tax_return_reference" => "RETURN-2026"
               })

      assert %{status: ["can only be filed or refused by revising the posted entry"]} =
               errors_on(changeset)

      assert Repo.reload!(entry).status == "uncategorized"
    end
  end

  describe "revise_tax_deduction_claim/3" do
    setup do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)

      {:ok, posted} =
        Accounting.post_entry(entry, user.id, "Software", "need", nil, %{"status" => "candidate"})

      %{user: user, scope: scope, entry: posted}
    end

    test "disallowing a claimed deduction zeroes the amount and logs both decisions", %{
      user: user,
      scope: scope,
      entry: entry
    } do
      assert {:ok, claimed} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{
                 "status" => "claimed",
                 "deductible_amount_cents" => 30_00,
                 "tax_return_reference" => " 2026 return "
               })

      assert claimed.tax_deduction_claim.status == "claimed"
      assert claimed.tax_deduction_claim.deductible_amount_cents == 30_00

      assert {:ok, disallowed} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{
                 status: "disallowed",
                 deductible_amount_cents: 30_00,
                 authority_name: "Steueramt Zürich",
                 authority_reference: "A-77",
                 reason: "  Private use, per 2027 assessment  "
               })

      assert {:ok, reloaded} = Accounting.get_journal_entry(entry.id, user.id)
      assert reloaded.tax_deduction_claim.status == "disallowed"
      assert reloaded.tax_deduction_claim.deductible_amount_cents == 0
      assert reloaded.tax_deduction_claim.notes == "Private use, per 2027 assessment"
      assert reloaded.tax_deduction_claim.tax_return_reference == "2026 return"
      assert disallowed.tax_deduction_claim.id == entry.tax_deduction_claim.id

      revisions =
        Repo.all(
          from e in EventLog,
            where:
              e.event_type == "tax_deduction_claim_revised" and
                e.invoice_id == ^to_string(entry.id) and e.user_id == ^user.id,
            order_by: e.id
        )

      assert [
               %{
                 "from_status" => "candidate",
                 "to_status" => "claimed",
                 "from_deductible_amount_cents" => 42_00,
                 "to_deductible_amount_cents" => 30_00,
                 "reason" => nil,
                 "tax_year" => 2026,
                 "correction" => false,
                 "from_tax_return_reference" => nil,
                 "to_tax_return_reference" => "2026 return"
               },
               %{
                 "from_status" => "claimed",
                 "to_status" => "disallowed",
                 "from_deductible_amount_cents" => 30_00,
                 "to_deductible_amount_cents" => 0,
                 "reason" => "Private use, per 2027 assessment",
                 "to_authority_name" => "Steueramt Zürich",
                 "to_authority_reference" => "A-77",
                 "to_tax_return_reference" => "2026 return"
               }
             ] = Enum.map(revisions, & &1.metadata)
    end

    test "defaults the deductible amount to the entry amount", %{scope: scope, entry: entry} do
      {:ok, _} = Accounting.revise_tax_deduction_claim(scope, entry, %{status: "not_deductible"})

      assert {:ok, revised} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{status: "candidate"})

      assert revised.tax_deduction_claim.deductible_amount_cents == 42_00
    end

    test "rejects an invalid status or a negative amount without logging", %{
      user: user,
      scope: scope,
      entry: entry
    } do
      assert {:error, changeset} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{status: "refunded"})

      assert %{status: ["is invalid"]} = errors_on(changeset)

      assert {:error, changeset} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{
                 status: "claimed",
                 deductible_amount_cents: -1
               })

      assert %{deductible_amount_cents: [_]} = errors_on(changeset)

      assert {:ok, reloaded} = Accounting.get_journal_entry(entry.id, user.id)
      assert reloaded.tax_deduction_claim.status == "candidate"
      refute Repo.get_by(EventLog, event_type: "tax_deduction_claim_revised")
    end

    test "caps the amount at the entry amount and logs nothing for an unchanged save", %{
      scope: scope,
      entry: entry
    } do
      assert {:error, changeset} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{
                 status: "claimed",
                 deductible_amount_cents: 42_01
               })

      assert %{deductible_amount_cents: ["must be between 0 and the invoice amount"]} =
               errors_on(changeset)

      attrs = %{
        status: "claimed",
        deductible_amount_cents: 42_00,
        reason: "Filed",
        tax_return_reference: "2026 return"
      }

      assert {:ok, _} = Accounting.revise_tax_deduction_claim(scope, entry, attrs)
      assert {:ok, same} = Accounting.revise_tax_deduction_claim(scope, entry, attrs)
      assert same.tax_deduction_claim.status == "claimed"

      assert [%{metadata: %{"from_status" => "candidate", "to_status" => "claimed"}}] =
               Repo.all(from e in EventLog, where: e.event_type == "tax_deduction_claim_revised")
    end

    test "refuses another user's entry and an entry that is not posted yet", %{
      user: user,
      scope: scope,
      entry: entry
    } do
      other_scope = user_scope_fixture(user_fixture())

      assert {:error, :not_found} =
               Accounting.revise_tax_deduction_claim(other_scope, entry, %{status: "disallowed"})

      assert {:error, :not_posted} =
               Accounting.revise_tax_deduction_claim(scope, create_entry(scope, user), %{
                 status: "claimed"
               })

      assert {:ok, reloaded} = Accounting.get_journal_entry(entry.id, user.id)
      assert reloaded.tax_deduction_claim.status == "candidate"
      refute Repo.get_by(EventLog, event_type: "tax_deduction_claim_revised")
    end

    test "rejects a reason or an amount the columns cannot store, without logging", %{
      scope: scope,
      entry: entry
    } do
      assert {:error, changeset} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{
                 status: "claimed",
                 reason: String.duplicate("a", 256)
               })

      assert %{notes: [_]} = errors_on(changeset)

      assert {:error, changeset} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{
                 status: "claimed",
                 deductible_amount_cents: 2_147_483_648
               })

      assert "must be less than or equal to 2147483647" in errors_on(changeset).deductible_amount_cents
      refute Repo.get_by(EventLog, event_type: "tax_deduction_claim_revised")
    end

    test "creates the claim of an entry posted before tax claims existed", %{
      user: user,
      scope: scope,
      entry: entry
    } do
      Repo.delete_all(
        from c in ZaimuTomo.Accounting.TaxDeductionClaim, where: c.journal_entry_id == ^entry.id
      )

      assert {:ok, revised} =
               Accounting.revise_tax_deduction_claim(scope, entry, %{status: "candidate"})

      assert revised.tax_deduction_claim.status == "candidate"
      assert revised.tax_deduction_claim.deductible_amount_cents == 42_00

      assert {:ok, reloaded} = Accounting.get_journal_entry(entry.id, user.id)
      assert reloaded.tax_deduction_claim.status == "candidate"

      event = Repo.get_by!(EventLog, event_type: "tax_deduction_claim_revised")
      assert event.metadata["from_status"] == nil
      assert event.metadata["to_status"] == "candidate"
    end

    test "posting and revising share the zero-deduction rule", %{user: user, scope: scope} do
      {:ok, posted} =
        Accounting.post_entry(create_entry(scope, user), user.id, "Software", "need", nil, %{
          "status" => "not_deductible",
          "deductible_amount_cents" => 500
        })

      assert posted.tax_deduction_claim.deductible_amount_cents == 0
    end

    test "follows the lifecycle: filing, refusal, and corrections with a reason", %{
      user: user,
      scope: scope,
      entry: entry
    } do
      revise = &Accounting.revise_tax_deduction_claim(scope, entry, &1)

      # A claim is refused only after it was filed, and filed only from candidate.
      assert {:error, changeset} =
               revise.(%{status: "disallowed", authority_name: "X", authority_reference: "1"})

      assert %{status: ["can't change from “Potentially deductible” to “Not allowed”"]} =
               errors_on(changeset)

      assert {:error, changeset} = revise.(%{status: "claimed"})
      assert %{tax_return_reference: ["can't be blank"]} = errors_on(changeset)

      assert {:ok, _} = revise.(%{status: "claimed", tax_return_reference: "2026 return"})

      assert {:error, changeset} = revise.(%{status: "not_deductible"})
      assert %{status: [_]} = errors_on(changeset)

      assert {:error, changeset} = revise.(%{status: "disallowed", authority_name: "Steueramt"})
      assert %{authority_reference: ["can't be blank"]} = errors_on(changeset)

      assert {:ok, _} =
               revise.(%{
                 status: "disallowed",
                 authority_name: "Steueramt",
                 authority_reference: "A-77",
                 reason: "Private use"
               })

      # Corrections undo a refusal or a filing, and need a reason.
      assert {:error, changeset} = revise.(%{status: "claimed"})
      assert %{notes: ["is required to correct a filed or refused claim"]} = errors_on(changeset)

      assert {:error, changeset} = revise.(%{status: "claimed", reason: " Private use "})

      assert %{notes: ["must explain the correction, not repeat the last reason"]} =
               errors_on(changeset)

      assert {:ok, reclaimed} = revise.(%{status: "claimed", reason: "Appeal upheld"})
      assert reclaimed.tax_deduction_claim.tax_return_reference == "2026 return"
      assert reclaimed.tax_deduction_claim.authority_name == nil

      assert {:ok, unfiled} = revise.(%{status: "candidate", reason: "Filed by mistake"})
      assert unfiled.tax_deduction_claim.tax_return_reference == nil

      corrections =
        Repo.all(
          from e in EventLog,
            where:
              e.event_type == "tax_deduction_claim_revised" and
                e.invoice_id == ^to_string(entry.id) and e.user_id == ^user.id,
            order_by: e.id,
            select:
              {e.metadata["to_status"], e.metadata["correction"],
               e.metadata["from_authority_name"]}
        )

      assert corrections == [
               {"claimed", false, nil},
               {"disallowed", false, nil},
               {"claimed", true, "Steueramt"},
               {"candidate", true, nil}
             ]
    end

    test "the database refuses a filed claim without its references", %{entry: entry} do
      claim = Repo.get_by!(ZaimuTomo.Accounting.TaxDeductionClaim, journal_entry_id: entry.id)

      assert {:error, changeset} =
               claim
               |> Ecto.Changeset.change(status: "claimed")
               |> then(
                 &Ecto.Changeset.check_constraint(&1, :tax_return_reference,
                   name: :tax_deduction_claims_claimed_return_reference_check
                 )
               )
               |> Repo.update()

      assert %{tax_return_reference: [_]} = errors_on(changeset)
    end
  end

  describe "monthly_spending/2" do
    test "aggregates posted entries by normalized category for the scoped user" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      other_scope = user_scope_fixture()

      create_entry(scope, user, ~D[2026-06-01], 1_200, "EUR", " groceries ")
      create_entry(scope, user, ~D[2026-06-30], 800, "USD", "GROCERIES")
      create_entry(scope, user, ~D[2026-06-15], 2_500, "CHF", "Software")
      create_entry(scope, user, ~D[2026-05-31], 9_999, "CHF", "Previous month")
      create_entry(other_scope, other_scope.user, ~D[2026-06-15], 7_500, "CHF", "Other user")

      assert %{
               month_start: ~D[2026-06-01],
               currency: "CHF",
               total_cents: 4_500,
               entry_count: 3,
               categories: [
                 %{category: "Software", total_cents: 2_500, entry_count: 1},
                 %{category: "Groceries", total_cents: 2_000, entry_count: 2}
               ]
             } = Accounting.monthly_spending(scope, ~D[2026-06-08])
    end

    test "excludes entries that have not been categorized and posted" do
      user = user_fixture()
      scope = user_scope_fixture(user)

      create_entry(scope, user, ~D[2026-06-08], 1_200, "CHF", nil)

      assert %{
               total_cents: 0,
               entry_count: 0,
               categories: []
             } = Accounting.monthly_spending(scope, ~D[2026-06-08])
    end

    test "displays spending in the user's base currency when set" do
      user = user_fixture()
      scope = user_scope_fixture(user)

      create_entry(scope, user, ~D[2026-06-01], 1_200, "EUR", "Groceries")

      {:ok, user} = Accounts.update_user_profile(user, %{base_currency: "JPY"})
      scope = user_scope_fixture(user)

      assert %{currency: "JPY"} = Accounting.monthly_spending(scope, ~D[2026-06-08])
    end

    test "excludes successful uploaded extractions awaiting review until they become journal entries" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope)

      extracted_content =
        extracted_content_fixture(document, user, %{
          extracted_data: %{
            amount_to_pay_cents: 3_333,
            invoice_date: "2026-06-09",
            invoice_number: "INV-JUNE",
            currency: "CHF",
            reason_for_payment: "June invoice",
            issuer: "June Vendor"
          }
        })

      pending_review_fixture(extracted_content)

      assert %{
               total_cents: 0,
               entry_count: 0,
               categories: []
             } = Accounting.monthly_spending(scope, ~D[2026-06-09])
    end

    test "does not count a categorized journal entry as an uncategorized pending extraction" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope)

      extracted_content =
        extracted_content_fixture(document, user, %{
          extracted_data: %{
            amount_to_pay_cents: 4_444,
            invoice_date: "2026-06-09",
            invoice_number: "INV-SOFTWARE",
            currency: "CHF",
            reason_for_payment: "Software subscription",
            issuer: "Software Vendor"
          }
        })

      decision = pending_review_fixture(extracted_content)
      {:ok, _decision} = Review.approve_invoice(extracted_content.id, user.id)
      {:ok, entry} = Accounting.get_journal_entry_for_decision(decision.id)
      {:ok, _entry} = Accounting.post_entry(entry, user.id, "Software", "need")

      assert %{
               total_cents: 4_444,
               entry_count: 1,
               categories: [
                 %{category: "Software", total_cents: 4_444, entry_count: 1}
               ]
             } = Accounting.monthly_spending(scope, ~D[2026-06-09])
    end

    test "does not create a journal entry when extracted invoice date is not ISO formatted" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      document = document_fixture(scope)

      extracted_content =
        extracted_content_fixture(document, user, %{
          extracted_data: %{
            amount_to_pay_cents: 2_162,
            invoice_date: "Jun 5~Jul 5, 2026",
            invoice_number: "FD2JAIMF-0002",
            currency: "USD",
            reason_for_payment: "Claude Pro Jun 5~Jul 5, 2026 subscription fee",
            issuer: "Anthropic, PBC"
          }
        })

      decision = pending_review_fixture(extracted_content)

      assert {:error, changeset} = Review.approve_invoice(extracted_content.id, user.id)
      assert %{date: ["can't be blank"]} = errors_on(changeset)
      assert :error = Accounting.get_journal_entry_for_decision(decision.id)
    end
  end

  describe "monthly_spending/2 (property)" do
    property "totals, counts, and per-category sums match an independently computed aggregate" do
      check all(entries <- entries_generator(), max_runs: 12) do
        user = user_fixture()
        scope = user_scope_fixture(user)

        Enum.each(entries, fn {amount_cents, day_offset, category} ->
          date = Date.add(~D[2026-06-01], day_offset)
          create_entry(scope, user, date, amount_cents, "CHF", category)
        end)

        result = Accounting.monthly_spending(scope, ~D[2026-06-15])

        expected_total = entries |> Enum.map(&elem(&1, 0)) |> Enum.sum()

        expected_by_category =
          entries
          |> Enum.group_by(&elem(&1, 2), &elem(&1, 0))
          |> Map.new(fn {category, amounts} -> {category, Enum.sum(amounts)} end)

        actual_by_category =
          Map.new(result.categories, fn %{category: category, total_cents: total} ->
            {category, total}
          end)

        assert result.total_cents == expected_total
        assert result.entry_count == length(entries)
        assert actual_by_category == expected_by_category
      end
    end

    property "entries outside the reference month never contribute to the total" do
      check all(amount_cents <- StreamData.integer(-50_000..50_000), max_runs: 15) do
        user = user_fixture()
        scope = user_scope_fixture(user)

        create_entry(scope, user, ~D[2026-05-31], amount_cents, "CHF", "Groceries")
        create_entry(scope, user, ~D[2026-07-01], amount_cents, "CHF", "Groceries")

        assert %{total_cents: 0, entry_count: 0, categories: []} =
                 Accounting.monthly_spending(scope, ~D[2026-06-15])
      end
    end
  end

  defp entries_generator do
    StreamData.list_of(
      StreamData.tuple({
        StreamData.integer(-50_000..50_000),
        StreamData.integer(0..27),
        StreamData.member_of(["Groceries", "Software", "Utilities", "Rent"])
      }),
      min_length: 1,
      max_length: 4
    )
  end

  describe "list_categories/1" do
    test "returns only the scoped user's categories, deduplicated with the latest spelling" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      other_scope = user_scope_fixture()

      older = create_entry(scope, user, ~D[2026-06-01], 100, "CHF", "groceries")
      set_timestamps(older, updated_at: ~U[2026-06-01 10:00:00Z])
      create_entry(scope, user, ~D[2026-06-02], 100, "CHF", " Groceries ")
      create_entry(scope, user, ~D[2026-06-03], 100, "CHF", "Software")
      create_entry(scope, user, ~D[2026-06-04], 100, "CHF", nil)
      create_entry(other_scope, other_scope.user, ~D[2026-06-05], 100, "CHF", "Secret hobby")
      create_entry(other_scope, other_scope.user, ~D[2026-06-05], 100, "CHF", "Software")

      assert Accounting.list_categories(scope) == ["Groceries", "Software"]
      assert Accounting.list_categories(other_scope) == ["Secret hobby", "Software"]
      assert Accounting.list_categories(user_scope_fixture()) == []
    end
  end

  describe "journal ledger queries" do
    test "group posted entries by invoice month and year, leaving out unbooked ones" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      other_scope = user_scope_fixture()

      _unbooked = create_entry(scope, user, ~D[2026-06-15], 999, "CHF", nil)
      june_chf = create_entry(scope, user, ~D[2026-06-01], 100, "CHF", "Software")
      june_eur = create_entry(scope, user, ~D[2026-06-30], 250, "EUR", "Software")
      june_chf2 = create_entry(scope, user, ~D[2026-06-20], 50, "CHF", "Groceries")
      july = create_entry(scope, user, ~D[2026-07-01], 7, "CHF", "Software")
      last_year = create_entry(scope, user, ~D[2025-12-31], 1, "CHF", "Software")
      create_entry(other_scope, other_scope.user, ~D[2026-06-10], 5000, "CHF", "Software")

      assert Accounting.posted_journal_entry_years(user.id) == [2026, 2025]

      assert Accounting.posted_journal_months(user.id, 2026) == [
               %{month: ~D[2026-07-01], count: 1, totals: [{"CHF", 7}]},
               %{month: ~D[2026-06-01], count: 3, totals: [{"CHF", 150}, {"EUR", 250}]}
             ]

      assert Accounting.posted_journal_months(user.id, 2025) == [
               %{month: ~D[2025-12-01], count: 1, totals: [{"CHF", 1}]}
             ]

      # The upper bound is exclusive, so July stays out of June's range.
      june = Accounting.list_posted_journal_entries(user.id, ~D[2026-06-01], ~D[2026-07-01])
      assert Enum.map(june, & &1.id) == [june_eur.id, june_chf2.id, june_chf.id]

      assert Accounting.posted_journal_months(user.id, 2026, tax_status: "candidate") == []

      assert Accounting.list_posted_journal_entries(
               user.id,
               ~D[2026-06-01],
               ~D[2026-07-01],
               tax_status: "undecided"
             )
             |> length() == 3

      assert Accounting.list_posted_journal_entries(user.id, ~D[2025-12-01], ~D[2026-08-01])
             |> Enum.map(& &1.id) ==
               [july.id, june_eur.id, june_chf2.id, june_chf.id, last_year.id]
    end

    test "search matches issuer, invoice number, category, description, and notes" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      other_scope = user_scope_fixture()

      swisscom =
        create_entry(scope, user, ~D[2026-06-01], 100, "CHF", "Telecom")
        |> Ecto.Changeset.change(issuer: "Swisscom AG", invoice_number: "SC-2026-07")
        |> Repo.update!()

      noted =
        create_entry(scope, user, ~D[2026-07-01], 250, "EUR", "Software")
        |> Ecto.Changeset.change(notes: "Paid 50% by the employer", description: "IDE licence")
        |> Repo.update!()

      _unbooked =
        create_entry(scope, user, ~D[2026-06-15], 999, "CHF", nil)
        |> Ecto.Changeset.change(issuer: "swisscom (Schweiz)")
        |> Repo.update!()

      other = create_entry(other_scope, other_scope.user, ~D[2026-06-10], 5, "CHF", "Telecom")
      other |> Ecto.Changeset.change(issuer: "Swisscom AG") |> Repo.update!()

      search = fn term ->
        user.id
        |> Accounting.list_posted_journal_entries(~D[2026-01-01], ~D[2027-01-01], search: term)
        |> Enum.map(& &1.id)
      end

      assert search.("  SWISSCOM ") == [swisscom.id]
      assert search.("sc-2026") == [swisscom.id]
      assert search.("telecom") == [swisscom.id]
      assert search.("ide lic") == [noted.id]
      assert search.("employer") == [noted.id]
      # LIKE wildcards are literal: "%" alone must not match every entry.
      assert search.("50%") == [noted.id]
      assert search.("%") == [noted.id]
      assert search.("_") == []
      assert search.("") |> Enum.sort() == Enum.sort([swisscom.id, noted.id])

      assert Accounting.posted_journal_months(user.id, 2026, search: "swisscom") == [
               %{month: ~D[2026-06-01], count: 1, totals: [{"CHF", 100}]}
             ]

      assert Accounting.posted_journal_months(user.id, 2026,
               search: "swisscom",
               tax_status: "candidate"
             ) == []
    end
  end

  describe "duplicate_candidates/2" do
    test "finds a numbered match case-insensitively regardless of whitespace" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user, invoice_number: "  INV-777  ", issuer: "Acme Corp")
      _other = create_entry(scope, user, invoice_number: "INV-888", issuer: "Acme Corp")

      data = %ExtractedData{
        issuer: " acme corp ",
        invoice_number: "inv-777",
        invoice_date: "2026-06-09",
        amount_to_pay_cents: 42_00,
        currency: "CHF"
      }

      assert [%JournalEntry{id: id}] = Accounting.duplicate_candidates(user.id, data)
      assert id == entry.id
      assert Accounting.strong_match?(data, Accounting.duplicate_candidates(user.id, data))
    end

    test "a numbered entry found through the unnumbered tuple is only a possible duplicate" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, invoice_number: "INV-777")

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: nil,
        invoice_date: "2026-06-09",
        amount_to_pay_cents: 42_00,
        currency: "CHF"
      }

      candidates = Accounting.duplicate_candidates(user.id, data)
      assert [%JournalEntry{invoice_number: "INV-777"}] = candidates
      refute Accounting.strong_match?(data, candidates)
      refute Accounting.strong_match?(%{data | invoice_number: "INV-777"}, [])
    end

    test "does not soft-match (or raise) when the amount is missing" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, invoice_number: nil)

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: nil,
        invoice_date: "2026-06-09",
        amount_to_pay_cents: nil,
        currency: "CHF"
      }

      assert [] = Accounting.duplicate_candidates(user.id, data)
    end

    test "never crosses the user boundary" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, invoice_number: "INV-777", issuer: "Acme Corp")

      other_user = user_fixture()
      other_scope = user_scope_fixture(other_user)

      _other_entry =
        create_entry(other_scope, other_user, invoice_number: "INV-777", issuer: "Acme Corp")

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: "INV-777",
        invoice_date: "2026-06-09",
        amount_to_pay_cents: 42_00,
        currency: "CHF"
      }

      assert [%JournalEntry{}] = Accounting.duplicate_candidates(user.id, data)
      assert [%JournalEntry{}] = Accounting.duplicate_candidates(other_user.id, data)
    end

    test "soft-matches unnumbered invoices only on the exact tuple" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user)

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: nil,
        invoice_date: "2026-06-09",
        amount_to_pay_cents: 42_00,
        currency: "CHF"
      }

      assert [%JournalEntry{}] = Accounting.duplicate_candidates(user.id, data)

      assert [] =
               Accounting.duplicate_candidates(user.id, %{
                 data
                 | amount_to_pay_cents: 43_00
               })

      assert [] =
               Accounting.duplicate_candidates(user.id, %{
                 data
                 | invoice_date: "2026-06-10"
               })
    end

    test "treats a whitespace-only number as missing and soft-matches" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, invoice_number: nil)

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: "   ",
        invoice_date: "2026-06-09",
        amount_to_pay_cents: 42_00,
        currency: "CHF"
      }

      assert [%JournalEntry{}] = Accounting.duplicate_candidates(user.id, data)
    end

    test "does not soft-match with a non-ISO date or missing currency" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user)

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: nil,
        invoice_date: "Jun 9, 2026",
        amount_to_pay_cents: 42_00,
        currency: "CHF"
      }

      assert [] = Accounting.duplicate_candidates(user.id, data)

      assert [] =
               Accounting.duplicate_candidates(user.id, %{
                 data
                 | invoice_date: "2026-06-09",
                   currency: nil
               })
    end

    test "the database blocks a second numbered entry for the same issuer" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, invoice_number: "INV-777", issuer: "Acme Corp")

      document = document_fixture(scope)

      extracted_content =
        extracted_content_fixture(document, user, %{
          extracted_data: %{
            amount_to_pay_cents: 42_00,
            invoice_date: "2026-06-09",
            invoice_number: "INV-777",
            currency: "CHF",
            reason_for_payment: "Same invoice again",
            issuer: "Acme Corp"
          }
        })

      {:ok, _} = Review.create_initial_decision(extracted_content)

      assert {:error, :duplicate_invoice} =
               Review.approve_invoice(extracted_content.id, user.id)
    end

    test "the database index normalizes issuer and number case and whitespace" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, invoice_number: "INV-777", issuer: "Acme Corp")

      # A separate pending decision, so only the invoice index can reject the row.
      extracted_content = extracted_content_fixture(document_fixture(scope), user, %{})
      {:ok, decision} = Review.create_initial_decision(extracted_content)

      changeset =
        JournalEntry.changeset_for_create(%{
          review_decision_id: decision.id,
          user_id: user.id,
          amount_cents: 42_00,
          currency: "CHF",
          date: ~D[2026-06-09],
          issuer: " acme corp ",
          invoice_number: "inv-777 "
        })

      assert {:error, changeset} = Repo.insert(changeset)
      assert Accounting.duplicate_error?(changeset)
    end

    test "duplicate_error?/1 ignores unrelated changeset errors" do
      changeset =
        %JournalEntry{}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(:invoice_number, "has already been recorded for this issuer")

      refute Accounting.duplicate_error?(changeset)
    end
  end

  describe "duplicate_check/3" do
    @file_a String.duplicate("a", 64)
    @file_b String.duplicate("b", 64)

    test "an exact same-user file match with different extracted facts is confirmable" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user, invoice_number: "INV-1", content_sha256: @file_a)
      assert entry.source_document_sha256 == @file_a

      # A second OCR run read different issuer, number, amount, and date.
      data = %ExtractedData{
        issuer: "ACME Holding",
        invoice_number: "INV-9",
        invoice_date: "2026-07-01",
        amount_to_pay_cents: 99_00,
        currency: "CHF"
      }

      assert Accounting.duplicate_candidates(user.id, data) == []

      assert %{verdict: :file_reuse, candidates: [%{entry: %{id: id}, reason: :same_file}]} =
               Accounting.duplicate_check(user.id, data, @file_a)

      assert id == entry.id
      refute Accounting.blocked?(Accounting.duplicate_check(user.id, data, @file_a))
      assert %{verdict: :none} = Accounting.duplicate_check(user.id, data, @file_b)
    end

    test "the same file with the same issuer, date, amount, and currency is blocked even with another number" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, invoice_number: "INV-1", content_sha256: @file_a)

      data = %ExtractedData{
        issuer: " acme corp ",
        invoice_number: "INV-2",
        invoice_date: "2026-06-09",
        amount_to_pay_cents: 42_00,
        currency: "chf"
      }

      check = Accounting.duplicate_check(user.id, data, @file_a)
      assert check.verdict == :same_file_blocked
      assert Accounting.blocked?(check)

      # Moving the date to a new period makes the reuse confirmable.
      assert %{verdict: :file_reuse} =
               Accounting.duplicate_check(user.id, %{data | invoice_date: "2026-07-09"}, @file_a)
    end

    test "a candidate matching both file and invoice number is listed once as the same file" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user, invoice_number: "INV-1", content_sha256: @file_a)

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: "INV-1",
        invoice_date: "2026-08-01",
        amount_to_pay_cents: 1,
        currency: "CHF"
      }

      assert %{verdict: :same_file_blocked, candidates: [%{entry: %{id: id}, reason: :same_file}]} =
               Accounting.duplicate_check(user.id, data, @file_a)

      assert id == entry.id
    end

    test "a file match plus a field match on another entry is blocked and lists both" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      file_entry = create_entry(scope, user, invoice_number: "INV-1", content_sha256: @file_a)
      number_entry = create_entry(scope, user, invoice_number: "INV-2", content_sha256: @file_b)

      data = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: "INV-2",
        invoice_date: "2026-08-01",
        amount_to_pay_cents: 1,
        currency: "CHF"
      }

      check = Accounting.duplicate_check(user.id, data, @file_a)
      assert check.verdict == :same_file_blocked

      assert Enum.map(check.candidates, &{&1.entry.id, &1.reason}) == [
               {file_entry.id, :same_file},
               {number_entry.id, :invoice_number}
             ]
    end

    test "field-only verdicts keep their meaning" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _numbered = create_entry(scope, user, invoice_number: "INV-1", content_sha256: @file_a)

      numbered = %ExtractedData{
        issuer: "Acme Corp",
        invoice_number: "INV-1",
        invoice_date: "2026-06-09",
        amount_to_pay_cents: 42_00,
        currency: "CHF"
      }

      assert %{verdict: :invoice_number, candidates: [%{reason: :invoice_number}]} =
               Accounting.duplicate_check(user.id, numbered, @file_b)

      assert %{verdict: :possible, candidates: [%{reason: :same_details}]} =
               Accounting.duplicate_check(user.id, %{numbered | invoice_number: nil}, nil)
    end

    test "never matches another user's file or a missing fingerprint" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      other_user = user_fixture()
      other_scope = user_scope_fixture(other_user)
      _other = create_entry(other_scope, other_user, issuer: "Other", content_sha256: @file_a)
      _legacy = create_entry(scope, user, issuer: "Legacy", content_sha256: nil)

      data = %ExtractedData{issuer: "Mine", invoice_number: "INV-5", currency: "CHF"}

      assert %{verdict: :none, candidates: []} =
               Accounting.duplicate_check(user.id, data, @file_a)

      assert %{verdict: :none, candidates: []} = Accounting.duplicate_check(user.id, data, nil)
    end

    test "the database allows one unconfirmed posting per file per user" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      _entry = create_entry(scope, user, issuer: "First", content_sha256: @file_a)

      insert = fn owner, attrs ->
        owner_scope = user_scope_fixture(owner)
        content = extracted_content_fixture(document_fixture(owner_scope), owner, %{})
        {:ok, decision} = Review.create_initial_decision(content)

        %{
          review_decision_id: decision.id,
          user_id: owner.id,
          amount_cents: 1,
          currency: "CHF",
          date: ~D[2026-01-01],
          issuer: "Unrelated #{System.unique_integer([:positive])}",
          source_document_sha256: @file_a
        }
        |> Map.merge(attrs)
        |> JournalEntry.changeset_for_create()
        |> Repo.insert()
      end

      assert {:error, changeset} = insert.(user, %{})
      assert Accounting.duplicate_error?(changeset)

      assert {"the same file has already been recorded", _} =
               changeset.errors[:source_document_sha256]

      assert {:ok, %JournalEntry{source_file_reuse_confirmed: true}} =
               insert.(user, %{source_file_reuse_confirmed: true})

      assert {:ok, _} = insert.(user_fixture(), %{})
      assert {:ok, _} = insert.(user, %{source_document_sha256: @file_b})
    end
  end

  describe "journal entry status" do
    test "moves only from uncategorized to posted, whoever writes" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      uncategorized = create_entry(scope, user)

      {:ok, posted} =
        Accounting.post_entry(create_entry(scope, user), user.id, "Software", "need")

      row = fn entry -> from(je in JournalEntry, where: je.id == ^entry.id) end

      for {entry, to} <- [{posted, "uncategorized"}, {posted, "void"}, {uncategorized, "void"}] do
        assert_raise Postgrex.Error, ~r/journal_entries_transition_check/, fn ->
          Repo.update_all(row.(entry), set: [status: to])
        end
      end

      assert %JournalEntry{status: "posted"} = Repo.get!(JournalEntry, posted.id)
      assert {1, _} = Repo.update_all(row.(posted), set: [notes: "Typo fixed"])
      assert {1, _} = Repo.update_all(row.(uncategorized), set: [status: "posted"])
    end

    test "starts uncategorized, whoever writes" do
      user = user_fixture()
      scope = user_scope_fixture(user)

      insert = fn status ->
        content = extracted_content_fixture(document_fixture(scope), user, %{})
        {:ok, decision} = Review.create_initial_decision(content)

        Repo.insert(%JournalEntry{
          review_decision_id: decision.id,
          user_id: user.id,
          amount_cents: 42_00,
          currency: "CHF",
          date: ~D[2026-06-09],
          status: status
        })
      end

      for status <- ~w(posted void) do
        assert_raise Ecto.ConstraintError, ~r/journal_entries_initial_status_check/, fn ->
          insert.(status)
        end
      end

      assert {:ok, %JournalEntry{status: "uncategorized"}} = insert.("uncategorized")
    end
  end

  describe "journal entry fingerprint" do
    test "cannot change once set, whoever writes" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user, content_sha256: @file_a)
      row = from(je in JournalEntry, where: je.id == ^entry.id)

      for set <- [
            [source_document_sha256: @file_b],
            [source_document_sha256: nil],
            [source_file_reuse_confirmed: true]
          ] do
        assert_raise Postgrex.Error, ~r/journal_entries_fingerprint_immutable_check/, fn ->
          Repo.update_all(row, set: set)
        end
      end

      assert %JournalEntry{source_document_sha256: @file_a, source_file_reuse_confirmed: false} =
               Repo.get!(JournalEntry, entry.id)

      assert {1, _} = Repo.update_all(row, set: [notes: "Typo fixed"])
    end

    test "a missing fingerprint can be filled once, with its reuse confirmation" do
      user = user_fixture()
      scope = user_scope_fixture(user)
      entry = create_entry(scope, user)
      row = from(je in JournalEntry, where: je.id == ^entry.id)

      assert_raise Postgrex.Error, ~r/journal_entries_fingerprint_immutable_check/, fn ->
        Repo.update_all(row, set: [source_file_reuse_confirmed: true])
      end

      assert {1, _} =
               Repo.update_all(row,
                 set: [source_document_sha256: @file_a, source_file_reuse_confirmed: true]
               )

      assert_raise Postgrex.Error, ~r/journal_entries_fingerprint_immutable_check/, fn ->
        Repo.update_all(row, set: [source_file_reuse_confirmed: false])
      end

      assert %JournalEntry{source_document_sha256: @file_a, source_file_reuse_confirmed: true} =
               Repo.get!(JournalEntry, entry.id)
    end
  end

  defp create_entry(scope, user, overrides \\ []) do
    {content_sha256, overrides} = Keyword.pop(overrides, :content_sha256)
    document = document_fixture(scope, %{content_sha256: content_sha256})

    extracted_data =
      %{
        amount_to_pay_cents: 42_00,
        invoice_date: "2026-06-09",
        invoice_number: "INV-" <> String.slice(Ecto.UUID.generate(), 0, 8),
        currency: "CHF",
        reason_for_payment: "Office supplies",
        issuer: "Acme Corp"
      }
      |> Map.merge(Map.new(overrides))

    extracted_content =
      extracted_content_fixture(document, user, %{extracted_data: extracted_data})

    decision = approved_review_fixture(extracted_content, user)

    # Approving posts the journal entry transactionally in the review context.
    {:ok, entry} = Accounting.get_journal_entry_for_decision(decision.id)
    entry
  end

  defp create_entry(scope, user, date, amount_cents, currency, category) do
    entry = create_entry(scope, user)

    entry =
      entry
      |> Ecto.Changeset.change(date: date, amount_cents: amount_cents, currency: currency)
      |> Repo.update!()

    if category do
      {:ok, entry} = Accounting.post_entry(entry, user.id, category, "need")
      entry
    else
      entry
    end
  end

  defp document_fixture(scope, attrs \\ %{}) do
    Repo.insert!(%Document{
      filename: "invoice.pdf",
      object_key: "documents/invoice.pdf",
      user_id: scope.user.id,
      content_sha256: attrs[:content_sha256]
    })
  end

  defp set_timestamps(entry, opts) do
    from(je in JournalEntry, where: je.id == ^entry.id)
    |> Repo.update_all(set: opts)
  end
end
