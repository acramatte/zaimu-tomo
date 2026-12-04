defmodule ZaimuTomoWeb.DocumentLive.IntelligenceComponents do
  @moduledoc """
  Function components for the document page's Draft explanation (Document
  Brief), Draft interpretation + user correction form, and Matters & Related
  Documents controls.

  Purely descriptive and audit-preserving: none of these controls modify
  extracted invoice fields, review decisions, journal entries, or tax claims.
  """

  use Phoenix.Component
  use ZaimuTomoWeb, :verified_routes

  import ZaimuTomoWeb.CoreComponents, only: [icon: 1, input: 1]
  import ZaimuTomoWeb.ZaimuComponents, only: [fmt_cents: 2]

  alias ZaimuTomo.DocumentIntelligence.BriefContract
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.Matters.DocumentRelationship
  alias ZaimuTomo.Matters.FinancialMatter

  attr :document, :map, required: true
  attr :stage, :atom, required: true
  attr :processing_state, :atom, required: true
  attr :has_ocr_text?, :boolean, required: true
  attr :brief, :map, default: nil
  attr :citations_by_excerpt_id, :map, default: %{}

  def brief_card(assigns) do
    ~H"""
    <section class="card" id="document-brief-card" style="margin-top:16px">
      <div class="card-head" style="margin-bottom:10px;flex-wrap:wrap;gap:8px">
        <div class="card-title">Draft explanation</div>
        <div style="display:flex;align-items:center;gap:6px">
          <.brief_status_pill brief={@brief} stage={@stage} />
          <button
            :if={@has_ocr_text? and (@brief == nil or @brief.status in ["failed", "stale", "ready"])}
            type="button"
            id="refresh-brief-btn"
            class="btn sm"
            phx-click="refresh_brief"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
            {if @brief && @brief.status == "failed", do: "Retry brief", else: "Refresh brief"}
          </button>
        </div>
      </div>

      <p :if={@stage != :posted} class="muted" style="font-size:12px;margin:0 0 10px">
        Draft explanation — unverified until you confirm the source document. Never changes accounting or tax records.
      </p>

      <%= cond do %>
        <% @brief && @brief.status == "ready" && is_map(@brief.content) -> %>
          <.ready_brief_body
            brief={@brief}
            citations={@citations_by_excerpt_id}
          />
        <% @brief && @brief.status == "pending" -> %>
          <div class="muted" id="brief-pending" style="display:flex;align-items:center;gap:10px">
            <span class="spinner"></span> Generating cited draft explanation…
          </div>
        <% @brief && @brief.status == "stale" -> %>
          <div id="brief-stale" class="muted" style="font-size:13px">
            Source details or linked relationships changed, so the previous draft explanation is out of date. Refresh to generate a current brief.
          </div>
        <% @brief && @brief.status == "failed" -> %>
          <div id="brief-failed" class="muted" style="font-size:13px">
            {get_in(@brief.error_details || %{}, ["message"]) ||
              "Draft explanation could not be generated. Retry to try again."}
          </div>
        <% @has_ocr_text? -> %>
          <div id="brief-not-generated" class="muted" style="font-size:13px">
            No draft explanation has been generated yet. Click Refresh brief to generate one from the persisted OCR text.
          </div>
        <% @processing_state == :processing -> %>
          <div id="brief-awaiting-ocr" class="muted" style="font-size:13px">
            Waiting for OCR text before generating a draft explanation.
          </div>
        <% true -> %>
          <div id="brief-insufficient" class="muted" style="font-size:13px">
            {BriefContract.insufficient_evidence_message()}
          </div>
      <% end %>
    </section>
    """
  end

  attr :brief, :map, default: nil
  attr :stage, :atom, required: true

  defp brief_status_pill(assigns) do
    ~H"""
    <%= case @brief && @brief.status do %>
      <% "ready" -> %>
        <div class="pill review">
          {if @stage == :posted, do: "Draft", else: "Draft · unverified"}
        </div>
      <% "pending" -> %>
        <div class="pill processing"><span class="pulse"></span>Generating</div>
      <% "stale" -> %>
        <div class="pill">Stale</div>
      <% "failed" -> %>
        <div class="pill failed">Failed</div>
      <% _ -> %>
        <div class="pill">Draft</div>
    <% end %>
    """
  end

  attr :brief, :map, required: true
  attr :citations, :map, required: true

  defp ready_brief_body(assigns) do
    content = assigns.brief.content
    assigns = assign(assigns, :content, content)

    ~H"""
    <div id="brief-ready-content">
      <p style="margin:0 0 12px;font-size:14px;line-height:1.5">{@content["summary"]}</p>

      <div class="detail-row">
        <div class="name muted">Document type</div>
        <div>{DocumentInterpretation.role_label(@content["current_document_role"])}</div>
      </div>
      <div :if={@content["issuer"]} class="detail-row">
        <div class="name muted">Issuer</div>
        <div>{@content["issuer"]}</div>
      </div>
      <div :if={@content["subject_label"]} class="detail-row">
        <div class="name muted">Subject</div>
        <div>{@content["subject_label"]}</div>
      </div>

      <div :if={(@content["periods"] || []) != []} style="margin-top:12px">
        <div class="invoice-section-title">Periods</div>
        <ul style="margin:6px 0;padding-left:18px;font-size:13px">
          <li :for={period <- @content["periods"]}>
            <strong>{period["label"]}</strong>
            <span class="muted"> ({period["kind"]})</span>
            <span :if={period["start_date"] || period["end_date"]} class="mono dim">
              · {period["start_date"] || "?"} → {period["end_date"] || "?"}
            </span>
            <.citation_refs ids={period["citation_excerpt_ids"]} citations={@citations} />
          </li>
        </ul>
      </div>

      <div :if={(@content["current_obligations"] || []) != []} style="margin-top:12px">
        <div class="invoice-section-title">Current obligations</div>
        <ul style="margin:6px 0;padding-left:18px;font-size:13px">
          <li :for={ob <- @content["current_obligations"]}>
            <span :if={is_integer(ob["amount_cents"]) && ob["currency"]} class="mono">
              {fmt_cents(ob["amount_cents"], ob["currency"])}
            </span>
            <span :if={ob["description"]}>{ob["description"]}</span>
            <span :if={ob["due_date"]} class="muted"> · Due {ob["due_date"]}</span>
            <span :if={ob["reference"]} class="mono dim"> · Ref {ob["reference"]}</span>
            <.citation_refs ids={ob["citation_excerpt_ids"]} citations={@citations} />
          </li>
        </ul>
      </div>

      <div :if={(@content["relationship_explanations"] || []) != []} style="margin-top:12px">
        <div class="invoice-section-title">Related documents</div>
        <ul style="margin:6px 0;padding-left:18px;font-size:13px">
          <li :for={rel <- @content["relationship_explanations"]}>
            <span class={[
              "pill",
              if(rel["support_level"] == "confirmed", do: "verified", else: "review")
            ]}>
              {rel["support_level"]}
            </span>
            <span>{rel["explanation"]}</span>
            <.citation_refs ids={rel["citation_excerpt_ids"]} citations={@citations} />
          </li>
        </ul>
      </div>

      <div :if={(@content["unknowns"] || []) != []} style="margin-top:12px" id="brief-unknowns">
        <div class="invoice-section-title">Unknowns</div>
        <ul style="margin:6px 0;padding-left:18px;font-size:13px" class="muted">
          <li :for={unknown <- @content["unknowns"]}>{unknown}</li>
        </ul>
      </div>

      <div :if={(@content["evidence"] || []) != []} style="margin-top:12px" id="brief-evidence">
        <div class="invoice-section-title">Citations &amp; source evidence</div>
        <ul style="margin:6px 0;padding-left:0;list-style:none;display:flex;flex-direction:column;gap:8px">
          <li :for={item <- @content["evidence"]} class="evidence-item">
            <% cited = Map.get(@citations, item["text_excerpt_id"]) %>
            <div style="display:flex;flex-wrap:wrap;gap:6px;align-items:center;font-size:12px">
              <div class={[
                "pill",
                if(item["support_level"] == "confirmed", do: "verified", else: "review")
              ]}>
                {item["support_level"]}
              </div>
              <strong>{item["claim"]}</strong>
              <span :if={cited} class="muted" style="overflow-wrap:anywhere">
                · <.link navigate={~p"/documents/#{cited.document_id}"}>{cited.filename}</.link>
                (p. {cited.page_number})
                ·
                <a href={~p"/documents/#{cited.document_id}/preview"} target="_blank" rel="noopener">Preview</a>
              </span>
            </div>
            <blockquote
              :if={cited}
              class="muted"
              style="margin:0;font-size:12px;border-left:2px solid var(--hairline);padding-left:8px;overflow-wrap:anywhere"
            >
              {excerpt_snippet(cited.body)}
            </blockquote>
          </li>
        </ul>
      </div>

      <div class="invoice-feedback" id="brief-feedback" style="margin-top:12px">
        <span class="muted">Was this explanation helpful?</span>
        <button
          type="button"
          id="brief-helpful-yes"
          class={["btn sm", @brief.feedback_helpful == true && "primary"]}
          phx-click="brief_feedback"
          phx-value-helpful="true"
        >
          This explanation helped
        </button>
        <button
          type="button"
          id="brief-helpful-no"
          class={["btn sm", @brief.feedback_helpful == false && "primary"]}
          phx-click="brief_feedback"
          phx-value-helpful="false"
        >
          Did not help
        </button>
      </div>
    </div>
    """
  end

  attr :ids, :list, default: []
  attr :citations, :map, required: true

  defp citation_refs(assigns) do
    ~H"""
    <span :if={is_list(@ids) and @ids != []} class="citation-refs mono dim">
      [<%= for {id, idx} <- Enum.with_index(@ids) do %>
        {if idx > 0, do: ", "}
        <%= case Map.get(@citations, id) do %>
          <% nil -> %>
            #{id}
          <% cited -> %>
            <a href={~p"/documents/#{cited.document_id}/preview"} target="_blank" rel="noopener">{cited.filename} p.{cited.page_number}</a>
        <% end %>
      <% end %>]
    </span>
    """
  end

  attr :interpretation_state, :map, required: true
  attr :show_correction_form?, :boolean, required: true
  attr :correction_values, :map, required: true

  def interpretation_card(assigns) do
    effective = assigns.interpretation_state.effective
    latest_machine = assigns.interpretation_state.latest_machine

    assigns =
      assigns
      |> assign(:effective, effective)
      |> assign(:latest_machine, latest_machine)

    ~H"""
    <section class="card" id="document-interpretation-card" style="margin-top:16px">
      <div class="card-head" style="margin-bottom:10px;flex-wrap:wrap;gap:8px">
        <div class="card-title">Document interpretation</div>
        <div style="display:flex;align-items:center;gap:6px">
          <div :if={@effective && @effective.source == "user"} class="pill verified">
            User-confirmed
          </div>
          <div :if={@effective && @effective.source == "machine"} class="pill review">
            Machine draft
          </div>
          <div
            :if={!@effective && @latest_machine && @latest_machine.status == "failed"}
            class="pill failed"
          >
            Failed
          </div>
          <button
            type="button"
            id="toggle-interpretation-correction"
            class="btn sm"
            phx-click="toggle_interpretation_form"
          >
            {if @show_correction_form?, do: "Cancel", else: "Correct interpretation"}
          </button>
        </div>
      </div>

      <div :if={@effective && !@show_correction_form?}>
        <div class="detail-row">
          <div class="name muted">Role</div>
          <div>{DocumentInterpretation.role_label(@effective.document_role)}</div>
        </div>
        <div :if={@effective.document_date} class="detail-row">
          <div class="name muted">Document date</div>
          <div class="mono">{Date.to_iso8601(@effective.document_date)}</div>
        </div>
        <div :if={@effective.issuer} class="detail-row">
          <div class="name muted">Issuer</div>
          <div>{@effective.issuer}</div>
        </div>
        <div :if={@effective.subject_label} class="detail-row">
          <div class="name muted">Subject</div>
          <div>{@effective.subject_label}</div>
        </div>
        <div :if={(@effective.reference_numbers || []) != []} class="detail-row">
          <div class="name muted">References</div>
          <div class="mono dim">
            {Enum.map_join(@effective.reference_numbers, " · ", &"#{&1.kind}: #{&1.value}")}
          </div>
        </div>
      </div>

      <p
        :if={!@effective && !@show_correction_form?}
        class="muted"
        style="font-size:13px;margin:0"
      >
        <%= if @latest_machine && @latest_machine.status == "failed" do %>
          Automatic interpretation failed. You can enter a manual correction above.
        <% else %>
          No interpretation recorded yet.
        <% end %>
      </p>

      <.form
        :if={@show_correction_form?}
        for={%{}}
        as={:interpretation}
        id="interpretation-correction-form"
        phx-submit="save_interpretation_correction"
      >
        <div class="invoice-fields">
          <div class="invoice-field-pair">
            <.input
              id="interp-role"
              name="interpretation[document_role]"
              type="select"
              label="Document role"
              value={@correction_values["document_role"]}
              options={DocumentInterpretation.role_options()}
            />
            <.input
              id="interp-date"
              name="interpretation[document_date]"
              label="Document date"
              placeholder="YYYY-MM-DD"
              value={@correction_values["document_date"]}
            />
          </div>
          <div class="invoice-field-pair">
            <.input
              id="interp-issuer"
              name="interpretation[issuer]"
              label="Issuer"
              value={@correction_values["issuer"]}
            />
            <.input
              id="interp-subject"
              name="interpretation[subject_label]"
              label="Subject"
              value={@correction_values["subject_label"]}
            />
          </div>
        </div>
        <p class="muted" style="font-size:12px;margin:8px 0 0">
          Your correction takes precedence over machine output while keeping the original draft for audit.
        </p>
        <div class="invoice-actions" style="margin-top:12px">
          <button type="button" class="btn sm ghost" phx-click="toggle_interpretation_form">
            Cancel
          </button>
          <button type="submit" class="btn sm primary" phx-disable-with="Saving…">
            Save correction
          </button>
        </div>
      </.form>
    </section>
    """
  end

  attr :document, :map, required: true
  attr :linked_matters, :list, required: true
  attr :available_matters, :list, required: true
  attr :relationships, :list, required: true
  attr :other_documents, :list, required: true

  def matters_and_relationships_card(assigns) do
    ~H"""
    <section class="card" id="document-matters-card" style="margin-top:16px">
      <div class="card-head" style="margin-bottom:10px;flex-wrap:wrap;gap:8px">
        <div class="card-title">Matters &amp; relationships</div>
        <.link class="btn sm" navigate={~p"/matters"}>All matters</.link>
      </div>

      <div class="invoice-section-title" style="margin-top:0">Matters</div>
      <div :if={@linked_matters == []} class="muted" style="font-size:13px;margin:6px 0 12px">
        Not linked to any matter yet.
      </div>
      <div
        :for={entry <- @linked_matters}
        class="intelligence-link-row"
        id={"doc-matter-link-#{entry.link.id}"}
      >
        <div style="display:flex;flex-wrap:wrap;align-items:center;gap:6px">
          <.link navigate={~p"/matters/#{entry.matter}"}><strong>{entry.matter.title}</strong></.link>
          <div class={["pill", if(entry.link_state == :confirmed, do: "verified", else: "review")]}>
            {if entry.link_state == :confirmed, do: "Confirmed", else: "Suggested"}
          </div>
        </div>
        <div style="display:flex;gap:6px;flex-shrink:0">
          <button
            :if={entry.link_state == :suggested}
            type="button"
            class="btn sm primary"
            phx-click="confirm_matter_link"
            phx-value-id={entry.link.id}
          >
            Confirm
          </button>
          <button
            :if={entry.link_state == :suggested}
            type="button"
            class="btn sm ghost"
            phx-click="reject_matter_link"
            phx-value-id={entry.link.id}
          >
            Reject
          </button>
          <button
            :if={entry.link_state == :confirmed}
            type="button"
            class="btn sm ghost"
            phx-click="unlink_matter"
            phx-value-matter_id={entry.matter.id}
          >
            Unlink
          </button>
        </div>
      </div>

      <.form
        :if={@available_matters != []}
        for={%{}}
        as={:matter_link}
        id="document-link-matter-form"
        phx-submit="link_existing_matter"
        style="margin-top:10px"
      >
        <div style="display:flex;gap:8px;align-items:flex-end;flex-wrap:wrap">
          <div style="flex:1;min-width:180px">
            <.input
              id="doc-link-matter-id"
              name="matter_link[matter_id]"
              type="select"
              label="Link to existing matter"
              value=""
              prompt="Choose a matter"
              options={Enum.map(@available_matters, &{&1.title, &1.id})}
              required
            />
          </div>
          <button type="submit" class="btn sm">Link</button>
        </div>
      </.form>

      <.form
        for={%{}}
        as={:new_matter}
        id="document-create-matter-form"
        phx-submit="create_and_link_matter"
        style="margin-top:10px"
      >
        <div style="display:flex;gap:8px;align-items:flex-end;flex-wrap:wrap">
          <div style="flex:1;min-width:180px">
            <.input
              id="doc-new-matter-title"
              name="new_matter[title]"
              label="Or create a new matter"
              value=""
              placeholder="e.g. Zurich Tax 2025–2026"
              required
            />
          </div>
          <div style="width:140px">
            <.input
              id="doc-new-matter-kind"
              name="new_matter[kind]"
              type="select"
              label="Kind"
              value="tax"
              options={FinancialMatter.kind_options()}
            />
          </div>
          <button type="submit" class="btn sm primary">Create &amp; link</button>
        </div>
      </.form>

      <div class="invoice-section-title" style="margin-top:16px">Direct document relationships</div>
      <div :if={@relationships == []} class="muted" style="font-size:13px;margin:6px 0 12px">
        No direct relationships recorded.
      </div>
      <div
        :for={rel <- @relationships}
        class="intelligence-link-row"
        id={"doc-relationship-#{rel.id}"}
      >
        <% peer =
          if rel.source_document_id == @document.id,
            do: rel.target_document,
            else: rel.source_document %>
        <div style="font-size:13px">
          <div style="display:flex;flex-wrap:wrap;align-items:center;gap:6px">
            <div class={["pill", if(rel.status == "confirmed", do: "verified", else: "review")]}>
              {if rel.status == "confirmed", do: "Confirmed", else: "Suggested"}
            </div>
            <strong>{DocumentRelationship.type_label(rel.relationship_type)}</strong>
            <span>· <.link navigate={~p"/documents/#{peer}"}>{peer.filename}</.link></span>
          </div>
          <div :if={rel.rationale} class="muted" style="font-size:12px;margin-top:4px">
            {rel.rationale}
          </div>
        </div>
        <div :if={rel.status == "suggested"} style="display:flex;gap:6px;flex-shrink:0">
          <button
            type="button"
            id={"confirm-rel-#{rel.id}"}
            class="btn sm primary"
            phx-click="confirm_relationship"
            phx-value-id={rel.id}
          >
            Confirm
          </button>
          <button
            type="button"
            id={"reject-rel-#{rel.id}"}
            class="btn sm ghost"
            phx-click="reject_relationship"
            phx-value-id={rel.id}
          >
            Reject
          </button>
        </div>
      </div>

      <.form
        :if={@other_documents != []}
        for={%{}}
        as={:relationship}
        id="document-add-relationship-form"
        phx-submit="create_relationship"
        style="margin-top:10px"
      >
        <div class="invoice-field-pair">
          <.input
            id="doc-rel-type"
            name="relationship[relationship_type]"
            type="select"
            label="Relationship"
            value="references"
            options={DocumentRelationship.type_options()}
          />
          <.input
            id="doc-rel-target"
            name="relationship[target_document_id]"
            type="select"
            label="Target document"
            value=""
            prompt="Choose a document"
            options={Enum.map(@other_documents, &{&1.filename, &1.id})}
            required
          />
        </div>
        <div class="invoice-actions" style="margin-top:8px">
          <span></span>
          <button type="submit" class="btn sm">Connect documents</button>
        </div>
      </.form>
    </section>
    """
  end

  defp excerpt_snippet(body) when is_binary(body) do
    if String.length(body) > 260 do
      String.slice(body, 0, 260) <> "…"
    else
      body
    end
  end
end
