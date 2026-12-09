defmodule ZaimuTomoWeb.DocumentLive.IntelligenceComponents do
  @moduledoc """
  Archive-context components for `DocumentLive.Show`: the header matter pills,
  the one-line document interpretation (with inline correction), the
  `Context & timeline` / `Accounting` mode switch, the full-width matter strip
  (chronological tickets grouped by tax/service period, direct relationships,
  and one search box for linking), and the cited Draft explanation.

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

  attr :document, :map, required: true
  attr :stage, :atom, required: true
  attr :processing_state, :atom, required: true
  attr :has_ocr_text?, :boolean, required: true
  attr :brief, :map, default: nil
  attr :brief_running?, :boolean, default: false
  attr :citations_by_excerpt_id, :map, default: %{}

  def brief_card(assigns) do
    stalled_pending? =
      assigns.brief != nil and assigns.brief.status == "pending" and not assigns.brief_running?

    can_refresh? =
      assigns.has_ocr_text? and
        (assigns.brief == nil or
           assigns.brief.status in ["failed", "stale", "ready"] or
           stalled_pending?)

    retry_label? =
      assigns.brief != nil and (assigns.brief.status == "failed" or stalled_pending?)

    assigns =
      assigns
      |> assign(:stalled_pending?, stalled_pending?)
      |> assign(:can_refresh?, can_refresh?)
      |> assign(:retry_label?, retry_label?)

    ~H"""
    <section class="card" id="document-brief-card">
      <div class="card-head" style="margin-bottom:10px;flex-wrap:wrap;gap:8px">
        <div class="card-title">Draft explanation</div>
        <div style="display:flex;align-items:center;gap:6px">
          <.brief_status_pill brief={@brief} stalled_pending?={@stalled_pending?} stage={@stage} />
          <button
            :if={@can_refresh?}
            type="button"
            id="refresh-brief-btn"
            class="btn sm"
            phx-click="refresh_brief"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
            {if @retry_label?, do: "Retry brief", else: "Refresh brief"}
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
        <% @stalled_pending? -> %>
          <div id="brief-stalled" class="muted" style="font-size:13px">
            Draft explanation generation stalled with no active background job. Click Retry brief to try again.
          </div>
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
  attr :stalled_pending?, :boolean, default: false
  attr :stage, :atom, required: true

  defp brief_status_pill(assigns) do
    ~H"""
    <%= cond do %>
      <% @stalled_pending? -> %>
        <div class="pill failed">Stalled</div>
      <% @brief && @brief.status == "ready" -> %>
        <div class="pill review">
          {if @stage == :posted, do: "Draft", else: "Draft · unverified"}
        </div>
      <% @brief && @brief.status == "pending" -> %>
        <div class="pill processing"><span class="pulse"></span>Generating</div>
      <% @brief && @brief.status == "stale" -> %>
        <div class="pill">Stale</div>
      <% @brief && @brief.status == "failed" -> %>
        <div class="pill failed">Failed</div>
      <% true -> %>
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
      <p style="margin:0 0 12px;font-size:14px;line-height:1.5">
        {@content["summary"]}
        <.citation_refs ids={@content["summary_citation_excerpt_ids"]} citations={@citations} />
      </p>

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
        <ul class="evidence-list">
          <li :for={item <- @content["evidence"]}>
            <% cited = Map.get(@citations, item["text_excerpt_id"]) %>
            <details class="evidence-item">
              <summary>
                <span class={[
                  "pill",
                  if(item["support_level"] == "confirmed", do: "verified", else: "review")
                ]}>
                  {item["support_level"]}
                </span>
                <span class="evidence-claim">{item["claim"]}</span>
                <span :if={cited} class="muted mono" style="font-size:11px">
                  p. {cited.page_number}
                </span>
              </summary>
              <blockquote :if={cited} class="evidence-quote">
                {excerpt_snippet(cited.body)}
              </blockquote>
              <div :if={cited} class="muted" style="font-size:12px;overflow-wrap:anywhere">
                <.link navigate={~p"/documents/#{cited.document_id}"}>{cited.filename}</.link>
                (p. {cited.page_number}) ·
                <a
                  href={~p"/documents/#{cited.document_id}/preview"}
                  target="_blank"
                  rel="noopener"
                >
                  Preview
                </a>
              </div>
            </details>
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
            <a
              href={~p"/documents/#{cited.document_id}/preview"}
              target="_blank"
              rel="noopener"
            >{cited.filename} p.{cited.page_number}</a>
        <% end %>
      <% end %>]
    </span>
    """
  end

  @doc """
  The matters this document belongs to, as pills for the header ribbon. A
  suggested matter is dashed; a document without one offers to assign it.
  """
  attr :linked_matters, :list, required: true

  def matter_pills(assigns) do
    ~H"""
    <.link
      :for={entry <- @linked_matters}
      id={"document-matter-pill-#{entry.matter.id}"}
      class={["matter-pill", entry.link_state == :suggested && "suggested"]}
      navigate={~p"/matters/#{entry.matter}"}
      title={if entry.link_state == :suggested, do: "Suggested matter", else: "Matter"}
    >
      <.icon name="hero-folder" class="w-3.5 h-3.5" />
      <span class="matter-pill-text">{entry.matter.title}</span>
      <span :if={entry.link_state == :suggested} class="muted">· Suggested</span>
    </.link>
    <button
      :if={@linked_matters == []}
      type="button"
      id="document-assign-matter"
      class="matter-pill empty"
      phx-click="set_mode"
      phx-value-mode="context"
    >
      <.icon name="hero-plus" class="w-3.5 h-3.5" /> Assign to matter
    </button>
    """
  end

  @doc """
  What the document is (role, issuer, subject, reference, date) as one line
  under the title, with an inline correction form.
  """
  attr :interpretation_state, :map, required: true
  attr :show_correction_form?, :boolean, required: true
  attr :correction_values, :map, required: true

  def interpretation_line(assigns) do
    effective = assigns.interpretation_state.effective
    latest_machine = assigns.interpretation_state.latest_machine

    assigns =
      assigns
      |> assign(:effective, effective)
      |> assign(:failed?, !effective && latest_machine && latest_machine.status == "failed")
      |> assign(:facts, interpretation_facts(effective))

    ~H"""
    <div id="document-interpretation">
      <div class="interpretation-line">
        <span :for={{fact, index} <- Enum.with_index(@facts)} class={index == 0 && "dim"}>
          <span :if={index > 0} class="sep" aria-hidden="true">·</span>
          {fact}
        </span>
        <span :if={!@effective} class="muted">
          {if @failed?, do: "Could not tell what this document is", else: "Not interpreted yet"}
        </span>
        <span :if={@effective && @effective.source == "user"} class="pill verified">
          User-confirmed
        </span>
        <span :if={@effective && @effective.source == "machine"} class="pill review">
          Machine draft
        </span>
        <button
          type="button"
          id="toggle-interpretation-correction"
          class="btn sm ghost"
          phx-click="toggle_interpretation_form"
        >
          {cond do
            @show_correction_form? -> "Cancel"
            @effective -> "Correct"
            true -> "Describe document"
          end}
        </button>
      </div>

      <.form
        :if={@show_correction_form?}
        for={%{}}
        as={:interpretation}
        id="interpretation-correction-form"
        class="card"
        style="margin-top:10px"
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
    </div>
    """
  end

  defp interpretation_facts(nil), do: []

  defp interpretation_facts(effective) do
    reference =
      case effective.reference_numbers do
        [%{value: value} | _] -> "Ref #{value}"
        _ -> nil
      end

    Enum.reject(
      [
        DocumentInterpretation.role_label(effective.document_role),
        effective.issuer,
        effective.subject_label,
        reference,
        effective.document_date && Date.to_iso8601(effective.document_date)
      ],
      &(&1 in [nil, ""])
    )
  end

  @doc """
  Switches the page between the archive view (`Context & timeline`) and the
  invoice workflow (`Accounting`).
  """
  attr :mode, :atom, required: true
  attr :suggestion_count, :integer, required: true

  def mode_tabs(assigns) do
    ~H"""
    <nav class="mode-tabs" id="document-mode-tabs" aria-label="Document view">
      <button
        type="button"
        id="mode-tab-context"
        class={["mode-tab", @mode == :context && "active"]}
        aria-current={@mode == :context && "page"}
        phx-click="set_mode"
        phx-value-mode="context"
      >
        Context &amp; timeline
        <span :if={@suggestion_count > 0} class="pill review">
          {@suggestion_count} suggested
        </span>
      </button>
      <button
        type="button"
        id="mode-tab-accounting"
        class={["mode-tab", @mode == :accounting && "active"]}
        aria-current={@mode == :accounting && "page"}
        phx-click="set_mode"
        phx-value-mode="accounting"
      >
        Accounting
      </button>
    </nav>
    """
  end

  @doc """
  The full-width strip above the preview: the primary matter's documents in
  date order, grouped by the period they concern, with suggestions to confirm
  or dismiss, direct relationships, and one search box that links a matter,
  creates one, or connects another document on demand.
  """
  attr :document, :map, required: true
  attr :linked_matters, :list, required: true
  attr :timeline, :list, required: true
  attr :relationships, :list, required: true
  attr :matched_matters, :list, required: true
  attr :matched_documents, :list, required: true
  attr :link_query, :string, required: true
  attr :link_type, :string, required: true

  def matter_strip(assigns) do
    assigns =
      assigns
      |> assign(:primary, List.first(assigns.linked_matters))
      |> assign(:groups, timeline_groups(assigns.timeline))

    ~H"""
    <section
      id="matter-strip"
      class={["card matter-strip", (!@primary || @primary.link_state == :suggested) && "dashed"]}
    >
      <div class="card-head matter-strip-head">
        <div style="min-width:0">
          <%= if @primary do %>
            <div class="card-title">
              <.link navigate={~p"/matters/#{@primary.matter}"}>{@primary.matter.title}</.link>
            </div>
            <div class="muted" style="font-size:12px">
              {if @primary.link_state == :suggested,
                do: "Suggested matter for this document",
                else:
                  "#{length(@timeline)} #{if length(@timeline) == 1, do: "document", else: "documents"} in this matter"}
            </div>
          <% else %>
            <div class="card-title">Not in a matter</div>
            <div class="muted" style="font-size:12px">
              Assign a matter or connect a related document below.
            </div>
          <% end %>
        </div>
        <div :if={@primary} style="display:flex;gap:6px;flex-wrap:wrap">
          <.suggestion_actions
            :if={@primary.link_state == :suggested}
            confirm_id="confirm-matter-link"
            reject_id="reject-matter-link"
            confirm_event="confirm_matter_link"
            reject_event="reject_matter_link"
            target_id={@primary.link.id}
          />
          <button
            :if={@primary.link_state == :confirmed}
            type="button"
            id="unlink-matter"
            class="btn sm ghost"
            phx-click="unlink_matter"
            phx-value-matter_id={@primary.matter.id}
          >
            Remove from matter
          </button>
        </div>
      </div>

      <div :if={@groups != []} class="matter-periods" id="matter-strip-periods">
        <div :for={{label, entries} <- @groups} class="matter-period">
          <div class="matter-period-label">{label}</div>
          <div class="matter-tickets">
            <.ticket :for={entry <- entries} entry={entry} current_id={@document.id} />
          </div>
        </div>
      </div>

      <div :if={@relationships != []} class="matter-edges" id="document-relationships">
        <.relationship_row
          :for={rel <- @relationships}
          rel={rel}
          document={@document}
        />
      </div>

      <.link_search
        linked_matters={@linked_matters}
        matched_matters={@matched_matters}
        matched_documents={@matched_documents}
        query={@link_query}
        link_type={@link_type}
      />
    </section>
    """
  end

  attr :entry, :map, required: true
  attr :current_id, :integer, required: true

  defp ticket(assigns) do
    entry = assigns.entry
    interp = entry.interpretation

    assigns =
      assigns
      |> assign(:current?, entry.document.id == assigns.current_id)
      |> assign(:suggested?, entry.link_state == :suggested)
      |> assign(:role, if(interp, do: DocumentInterpretation.role_label(interp.document_role)))
      |> assign(:amount, ticket_amount(interp))

    ~H"""
    <div
      id={"matter-ticket-#{@entry.document.id}"}
      class={["matter-ticket", @current? && "current", @suggested? && "suggested"]}
      aria-current={@current? && "page"}
    >
      <div class="matter-ticket-date mono">
        {Calendar.strftime(@entry.timeline_date, "%d %b %Y")}
        <span :if={@suggested?} class="matter-ticket-tag">Suggested</span>
      </div>
      <.link
        :if={!@current?}
        class="matter-ticket-title"
        navigate={~p"/documents/#{@entry.document}"}
      >
        {@role || @entry.document.filename}
      </.link>
      <div :if={@current?} class="matter-ticket-title">{@role || @entry.document.filename}</div>
      <div :if={@role} class="matter-ticket-file muted" title={@entry.document.filename}>
        {@entry.document.filename}
      </div>
      <div :if={@amount} class="matter-ticket-amount">
        <span class="mono">{elem(@amount, 0)}</span>
        <span :if={elem(@amount, 1)} class="muted">due {elem(@amount, 1)}</span>
      </div>
      <div :if={@suggested? and not @current?} class="matter-ticket-actions">
        <.suggestion_actions
          confirm_event="confirm_matter_link"
          reject_event="reject_matter_link"
          target_id={@entry.link.id}
        />
      </div>
    </div>
    """
  end

  attr :rel, :map, required: true
  attr :document, :map, required: true

  defp relationship_row(assigns) do
    rel = assigns.rel

    peer =
      if rel.source_document_id == assigns.document.id,
        do: rel.target_document,
        else: rel.source_document

    assigns =
      assigns
      |> assign(:peer, peer)
      |> assign(:label, DocumentRelationship.label_for(rel, assigns.document.id))

    ~H"""
    <div
      id={"doc-relationship-#{@rel.id}"}
      class={["matter-edge", @rel.status == "suggested" && "suggested"]}
    >
      <div style="min-width:0">
        <span class={["pill", if(@rel.status == "confirmed", do: "verified", else: "review")]}>
          {if @rel.status == "confirmed", do: "Confirmed", else: "Suggested"}
        </span>
        <strong>{@label}</strong>
        <.link navigate={~p"/documents/#{@peer}"}>{@peer.filename}</.link>
        <div :if={@rel.rationale} class="muted" style="font-size:12px;margin-top:2px">
          {@rel.rationale}
        </div>
      </div>
      <div :if={@rel.status == "suggested"} style="display:flex;gap:6px;flex-shrink:0">
        <.suggestion_actions
          confirm_id={"confirm-rel-#{@rel.id}"}
          reject_id={"reject-rel-#{@rel.id}"}
          confirm_event="confirm_relationship"
          reject_event="reject_relationship"
          target_id={@rel.id}
        />
      </div>
    </div>
    """
  end

  attr :confirm_event, :string, required: true
  attr :reject_event, :string, required: true
  attr :target_id, :integer, required: true
  attr :confirm_id, :string, default: nil
  attr :reject_id, :string, default: nil

  defp suggestion_actions(assigns) do
    ~H"""
    <button
      type="button"
      id={@confirm_id}
      class="btn sm primary"
      phx-click={@confirm_event}
      phx-value-id={@target_id}
    >
      Confirm
    </button>
    <button
      type="button"
      id={@reject_id}
      class="btn sm ghost"
      phx-click={@reject_event}
      phx-value-id={@target_id}
    >
      Not related
    </button>
    """
  end

  attr :linked_matters, :list, required: true
  attr :matched_matters, :list, required: true
  attr :matched_documents, :list, required: true
  attr :query, :string, required: true
  attr :link_type, :string, required: true

  defp link_search(assigns) do
    query = String.trim(assigns.query)
    needle = String.downcase(query)

    exact? =
      Enum.any?(assigns.matched_matters, &(String.downcase(&1.title) == needle)) or
        Enum.any?(assigns.linked_matters, &(String.downcase(&1.matter.title) == needle))

    assigns =
      assigns
      |> assign(:trimmed, query)
      |> assign(:can_create?, query != "" and not exact?)

    ~H"""
    <div class="link-search">
      <.form
        for={%{}}
        as={:link_search}
        id="document-link-search"
        phx-change="link_search"
        phx-submit="link_search"
      >
        <div class="link-search-row">
          <input
            id="document-link-query"
            name="link_search[query]"
            type="search"
            class="input"
            value={@query}
            placeholder="Search or create a matter, or connect a document…"
            autocomplete="off"
            phx-debounce="200"
            aria-label="Search matters and documents"
          />
          <select
            id="document-link-type"
            name="link_search[relationship_type]"
            class="input"
            aria-label="Connect documents as"
          >
            {Phoenix.HTML.Form.options_for_select(DocumentRelationship.type_options(), @link_type)}
          </select>
        </div>
      </.form>
      <div
        :if={@trimmed != ""}
        class="link-search-results"
        id="document-link-results"
      >
        <button
          :for={matter <- @matched_matters}
          type="button"
          class="link-search-option"
          id={"link-matter-#{matter.id}"}
          phx-click="link_existing_matter"
          phx-value-matter_id={matter.id}
        >
          <span>{matter.title}</span>
          <span class="pill">Add to matter</span>
        </button>
        <button
          :for={doc <- @matched_documents}
          type="button"
          class="link-search-option"
          id={"connect-document-#{doc.id}"}
          phx-click="connect_document"
          phx-value-id={doc.id}
        >
          <span>{doc.filename}</span>
          <span class="pill">Connect · {DocumentRelationship.type_label(@link_type)}</span>
        </button>
        <button
          :if={@can_create?}
          type="button"
          class="link-search-option"
          id="create-matter-option"
          phx-click="create_and_link_matter"
          phx-value-title={@trimmed}
        >
          <span>Create matter “{@trimmed}”</span>
          <span class="pill verified">New matter</span>
        </button>
        <div
          :if={@matched_matters == [] and @matched_documents == [] and not @can_create?}
          class="muted"
          style="padding:8px 10px;font-size:12px"
        >
          No matches.
        </div>
      </div>
    </div>
    """
  end

  defp timeline_groups(timeline) do
    timeline
    |> Enum.group_by(&period_label/1)
    |> Enum.sort_by(fn {_label, [first | _]} -> first.timeline_date end, Date)
  end

  defp period_label(%{interpretation: %{periods: [period | _]}} = entry) do
    year = (period.start_date || period.end_date || entry.timeline_date).year
    if period.kind == "tax_year", do: "Tax year #{year}", else: "#{year}"
  end

  defp period_label(entry), do: "#{entry.timeline_date.year}"

  defp ticket_amount(%{obligations: [%{amount_cents: cents, currency: currency} = ob | _]})
       when is_integer(cents) and is_binary(currency) do
    {fmt_cents(cents, currency), ob.due_date && Calendar.strftime(ob.due_date, "%d %b")}
  end

  defp ticket_amount(_interp), do: nil

  defp excerpt_snippet(body) when is_binary(body) do
    if String.length(body) > 260 do
      String.slice(body, 0, 260) <> "…"
    else
      body
    end
  end
end
