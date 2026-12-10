defmodule Ryker.Delivery.RoutingResponseCustodyTest do
  use Ryker.DataCase, async: true
  import Ecto.Query
  alias Ryker.Admission
  alias Ryker.Admission.Decision
  alias Ryker.Delivery.{RoutingResponse, RoutingResponseCustody}
  alias Ryker.Ingress.Inbox
  alias Ryker.Slack.Input
  alias Ryker.Work.DeliveryReceipt

  # Six async suites once shared T123:C456: sandbox transactions held the
  # conversation lock until test exit and cascaded into 15-second timeouts.
  # Keep this fixture's workspace distinct; production locks remain unchanged.

  @moduletag isolation: "REPEATABLE READ"

  @now ~U[2026-08-28 12:00:00.000000Z]

  # What routing sends by itself shows on the message's page and on Failures
  # while it is blocked. Until 2026-09-26 those pages heard of it from a
  # trigger's NOTIFY and a five-second poll; custody now announces it.
  test "a queued and claimed routing response reaches the pages that show it" do
    entry = record_input!("Ev-reaction-announced")
    input_id = entry.id
    :ok = RoutingResponseCustody.subscribe_routing_responses()
    :ok = Inbox.subscribe_input(input_id)

    assert {:ok, _applied} =
             Admission.commit(context!(entry), reaction!("eyes"), "decision:announced")

    %{id: id} = Repo.get_by!(RoutingResponse, input_id: input_id)
    assert_received {:routing_response_updated, ^id}
    assert_received {:input_updated, ^input_id}

    assert {:ok, %{response: %{id: ^id}}} =
             RoutingResponseCustody.claim_next("routing-response-worker", 60)

    assert_received {:routing_response_updated, ^id}
  end

  test "an accepted reaction becomes one durable leased delivery" do
    entry = record_input!("Ev-reaction-custody")
    context = context!(entry)
    reaction = reaction!("eyes")

    assert {:ok, applied} = Admission.commit(context, reaction, "decision:reaction-custody")
    assert applied.entry.status == :decided

    pending = Repo.get_by!(RoutingResponse, input_id: entry.id)
    assert pending.status == :pending
    assert pending.kind == :reaction
    assert pending.position == 1
    assert pending.delivery_ref == "ingress-reaction:#{entry.id}:1"
    assert pending.decision_ref == "decision:reaction-custody"
    assert pending.document == %{"emoji_name" => "eyes"}
    assert pending.transport == "slack"
    assert pending.conversation_ref == "slack:TREACTIONCUSTODY:C456"
    assert pending.thread_ref == "1787832000.000100"
    assert pending.source_item_ref == "1787832001.000200"

    assert {:ok, duplicate} =
             Admission.commit(context, reaction, "decision:reaction-custody")

    assert duplicate.status == :duplicate
    assert Repo.aggregate(RoutingResponse, :count) == 1

    assert {:ok, claim} = RoutingResponseCustody.claim_next("delivery:reaction:1", 60)
    assert claim.response.id == pending.id
    assert claim.response.attempt_count == 1

    assert {:ok, request} = RoutingResponseCustody.request(claim.response)
    assert request.kind == :reaction
    assert request.ref == pending.delivery_ref
    assert request.document == %{"emoji_name" => "eyes"}

    assert {:ok, crossed} =
             DeliveryReceipt.new(
               pending.delivery_ref,
               "slack",
               "slack:TREACTIONCUSTODY:C999",
               pending.thread_ref,
               pending.source_item_ref
             )

    assert RoutingResponseCustody.confirm_delivery(
             pending.delivery_ref,
             claim.lease_ref,
             crossed
           ) == {:error, :routing_response_receipt_mismatch}

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               pending.delivery_ref,
               pending.transport,
               pending.conversation_ref,
               pending.thread_ref,
               pending.source_item_ref
             )

    assert {:ok, delivered} =
             RoutingResponseCustody.confirm_delivery(
               pending.delivery_ref,
               claim.lease_ref,
               receipt
             )

    assert delivered.status == :delivered
    assert delivered.external_receipt == receipt
    assert delivered.delivered_at

    assert {:ok, exact_retry} =
             RoutingResponseCustody.confirm_delivery(
               pending.delivery_ref,
               claim.lease_ref,
               receipt
             )

    assert exact_retry.id == delivered.id

    assert {:ok, conflicting} =
             DeliveryReceipt.new(
               pending.delivery_ref,
               pending.transport,
               pending.conversation_ref,
               pending.thread_ref,
               "1787832001.000201"
             )

    assert RoutingResponseCustody.confirm_delivery(
             pending.delivery_ref,
             claim.lease_ref,
             conflicting
           ) == {:error, :routing_response_receipt_conflict}

    assert RoutingResponseCustody.claim_next("delivery:reaction:2", 60) == {:ok, nil}
  end

  # Routing answers "hi" itself. Its words are a message of their own in the
  # thread, so the receipt names the new message, never the one answered; a
  # reaction's receipt check refused every quick reply ever sent.
  test "a quick reply is one durable message in the thread, settled by its own receipt" do
    entry = record_input!("Ev-quick-reply-custody")

    assert {:ok, applied} =
             Admission.commit(
               context!(entry),
               quick_reply!("Hi! What can I help with?"),
               "decision:quick-reply-custody"
             )

    assert applied.entry.decision_action == :quick_reply
    assert applied.episode == nil

    pending = Repo.get_by!(RoutingResponse, input_id: entry.id)
    assert pending.kind == :message
    assert pending.delivery_ref == "ingress-message:#{entry.id}:1"
    assert pending.document == %{"message" => "Hi! What can I help with?"}

    assert {:ok, claim} = RoutingResponseCustody.claim_next("delivery:routing:quick", 60)
    assert {:ok, request} = RoutingResponseCustody.request(claim.response)
    assert request.kind == :message
    assert request.source_item_ref == nil
    assert request.thread_ref == "1787832000.000100"
    assert request.conversation_ref == "slack:TREACTIONCUSTODY:C456"
    assert request.document == %{"message" => "Hi! What can I help with?"}

    assert {:ok, elsewhere} =
             DeliveryReceipt.new(
               pending.delivery_ref,
               pending.transport,
               pending.conversation_ref,
               "1787832000.999999",
               "1787832002.000300"
             )

    assert RoutingResponseCustody.confirm_delivery(
             pending.delivery_ref,
             claim.lease_ref,
             elsewhere
           ) == {:error, :routing_response_receipt_mismatch}

    assert {:ok, receipt} =
             DeliveryReceipt.new(
               pending.delivery_ref,
               pending.transport,
               pending.conversation_ref,
               pending.thread_ref,
               "1787832002.000300"
             )

    assert {:ok, delivered} =
             RoutingResponseCustody.confirm_delivery(
               pending.delivery_ref,
               claim.lease_ref,
               receipt
             )

    assert delivered.status == :delivered
    assert delivered.external_receipt["message_ref"] == "1787832002.000300"
  end

  # A request to continue in the channel used to get another reply in the old thread.
  test "a quick reply follows a request to continue in the main conversation" do
    entry =
      record_input!(
        "Ev-continue-in-channel",
        :live,
        "1787832001.000200",
        "Let's continue in the channel"
      )

    decision =
      quick_reply!(["I found the update."])
      |> Ryker.Admission.Decision.document()
      |> Map.put("reply_placement", "move_to_main")

    assert {:ok, decision} = Ryker.Admission.Decision.parse(decision)
    assert {:ok, _} = Admission.commit(context!(entry), decision, "decision-main-conversation")
    assert [reply] = Repo.all(RoutingResponse.Query.by_input_id(entry.id))
    assert reply.conversation_ref == entry.destination_conversation_ref
    assert reply.thread_ref == nil
  end

  test "asking to start a thread in the DM anchors the reply under that message" do
    entry =
      record_input!("Ev-start-thread", :live, "1787832001.000200", "Let's talk in a thread.",
        channel: "DREPLY",
        thread: nil
      )

    decision = %{
      quick_reply!(["The deploy is the next item."])
      | reply_placement: "move_to_thread"
    }

    assert {:ok, _} = Admission.commit(context!(entry), decision, "decision-dm-thread")
    assert [%{thread_ref: thread}] = Repo.all(RoutingResponse.Query.by_input_id(entry.id))
    assert thread == entry.source_item_ref
  end

  # Andrew wrote "the handoff happens in #infra" in a DM and the quick reply
  # echoed Slack's <#C0BHTRPHXP0>, which arrived escaped, as that literal text
  # (Slack as Andrew, 2026-10-09). A channel or person the message itself named
  # is linked back; anything else the reply names stays inert text.
  test "a quick reply links the channel and person its message named, and nothing else" do
    entry =
      record_input!(
        "Ev-quick-reply-links",
        :live,
        "1787832001.000200",
        "Remember: the handoff is in <#C0BHTRPHXP0> with <@U0777ABC>."
      )

    assert {:ok, _applied} =
             Admission.commit(
               context!(entry),
               quick_reply!(
                 "Got it: handoff in <#C0BHTRPHXP0|infra> with <@U0777ABC>; not <#C0999ABC> or <@U0999ABC>."
               ),
               "decision:quick-reply-links"
             )

    pending = Repo.get_by!(RoutingResponse, input_id: entry.id)

    assert pending.document == %{
             "message" =>
               "Got it: handoff in [#infra](slack-channel:slack:TREACTIONCUSTODY:C0BHTRPHXP0) " <>
                 "with [@person](slack-user:U0777ABC); not <#C0999ABC> or <@U0999ABC>."
           }

    assert {:ok, authority} = Ryker.Slack.Mentions.authority_for_delivery(pending.delivery_ref)

    assert {:ok, %{"text" => text}} =
             Ryker.Slack.Renderer.render(Map.put(pending.document, "slack_mentions", authority))

    assert text ==
             "Got it: handoff in <#C0BHTRPHXP0> with <@U0777ABC>; " <>
               "not &lt;#C0999ABC&gt; or &lt;@U0999ABC&gt;."
  end

  # Andrew, 2026-09-26: routing could send one message or one emoji, so
  # "Now both reply and add a reaction" started a whole work run. Its quick
  # answer is now a few messages and emoji, and the person has to see the
  # words in the order routing wrote them: a retry, a lost lease or a second
  # worker must never send the second message before the first, or either twice.
  test "a quick answer's messages and emoji are each sent once, in the order routing wrote them" do
    entry = record_input!("Ev-quick-reply-several")

    assert {:ok, _applied} =
             Admission.commit(
               context!(entry),
               quick_reply!(["Hi again!", "Want me to check the deploy too?"], ["thumbsup"]),
               "decision:quick-reply-several"
             )

    assert {:ok, first} = RoutingResponseCustody.claim_next("delivery:routing:one", 60)
    assert {first.response.position, first.response.kind} == {1, :message}

    # The second message waits while the first is out, and still after the
    # first is put back for a retry.
    assert RoutingResponseCustody.claim_next("delivery:routing:two", 60) == {:ok, nil}

    assert {:ok, _deferred} =
             RoutingResponseCustody.defer(
               first.response.delivery_ref,
               first.lease_ref,
               1,
               "delivery_uncertain",
               "Slack's answer was lost."
             )

    Repo.update_all(RoutingResponse, set: [next_attempt_at: @now])
    assert {:ok, retried} = RoutingResponseCustody.claim_next("delivery:routing:three", 60)
    assert retried.response.id == first.response.id

    sent =
      Enum.map(1..3, fn position ->
        claim =
          if position == 1 do
            retried
          else
            assert {:ok, %{} = claim} =
                     RoutingResponseCustody.claim_next("delivery:routing:#{position}", 60)

            claim
          end

        response = claim.response
        assert response.position == position

        message_ref =
          if response.kind == :reaction,
            do: response.source_item_ref,
            else: "1787832002.00030#{position}"

        assert {:ok, receipt} =
                 DeliveryReceipt.new(
                   response.delivery_ref,
                   response.transport,
                   response.conversation_ref,
                   response.thread_ref,
                   message_ref
                 )

        assert {:ok, %RoutingResponse{status: :delivered}} =
                 RoutingResponseCustody.confirm_delivery(
                   response.delivery_ref,
                   claim.lease_ref,
                   receipt
                 )

        {response.kind, response.document, response.delivery_ref, message_ref}
      end)

    assert [
             {:message, %{"message" => "Hi again!"}, first_ref, "1787832002.000301"},
             {:message, %{"message" => "Want me to check the deploy too?"}, second_ref,
              "1787832002.000302"},
             {:reaction, %{"emoji_name" => "thumbsup"}, reaction_ref, "1787832001.000200"}
           ] = sent

    assert Enum.uniq([first_ref, second_ref, reaction_ref]) == [
             first_ref,
             second_ref,
             reaction_ref
           ]

    assert RoutingResponseCustody.claim_next("delivery:routing:done", 60) == {:ok, nil}
  end

  test "a shadow reaction is audited as a decision but never enters delivery custody" do
    entry = record_input!("Ev-shadow-reaction", :shadow)

    assert {:ok, applied} =
             Admission.commit(context!(entry), reaction!("eyes"), "decision:shadow-reaction")

    assert applied.entry.execution_mode == :shadow
    assert applied.entry.decision_action == :react
    refute Repo.get_by(RoutingResponse, input_id: entry.id)
    assert Repo.aggregate(RoutingResponse, :count) == 0
  end

  test "a transient reaction error releases its lease for an exact retry" do
    entry = record_input!("Ev-reaction-retry")

    assert {:ok, _applied} =
             Admission.commit(context!(entry), reaction!("heart"), "decision:retry")

    assert {:ok, first} = RoutingResponseCustody.claim_next("delivery:reaction:first", 60)

    assert {:ok, deferred} =
             RoutingResponseCustody.defer(
               first.response.delivery_ref,
               first.lease_ref,
               1,
               "delivery_uncertain",
               "The provider response was lost."
             )

    assert deferred.status == :pending
    assert deferred.lease_ref == nil
    assert deferred.next_attempt_at
    assert RoutingResponseCustody.claim_next("delivery:reaction:too-early", 60) == {:ok, nil}

    Repo.update_all(RoutingResponse, set: [next_attempt_at: @now])

    assert {:ok, retry} = RoutingResponseCustody.claim_next("delivery:reaction:retry", 60)
    assert retry.response.id == first.response.id
    assert retry.response.attempt_count == 2
    refute retry.lease_ref == first.lease_ref
  end

  # The routing delivery lane sleeps until this moment (`PollingWorker.idle_delay/2`):
  # an answer too late or missing leaves a due reaction or quick reply waiting out the
  # safety-net interval. The 2026-09-27 crash was in this family, a due-time aggregate
  # that came back without a zone and crashed every Work and delivery lane on each poll
  # while a row was due. Nothing ran this query against rows before.
  test "the routing lane sleeps until a response's retry or unrenewed lease" do
    since = Repo.now!()
    at = &DateTime.add(since, &1, :second)
    retried = record_input!("Ev-due-retry", :live, "1787832001.000301")
    leased = record_input!("Ev-due-lease", :live, "1787832001.000302")

    assert {:ok, _applied} =
             Admission.commit(context!(retried), reaction!("eyes"), "decision:due-retry")

    assert {:ok, _applied} =
             Admission.commit(
               context!(leased),
               quick_reply!(["On it.", "Checking the deploy."]),
               "decision:due-lease"
             )

    # Queued, and the second message waiting its turn: nothing waits on the clock.
    assert RoutingResponseCustody.next_due_at(since) == nil

    assert {:ok, first} = RoutingResponseCustody.claim_next("delivery:routing:due-retry", 60)
    assert first.response.input_id == retried.id

    assert {:ok, %RoutingResponse{lease_ref: nil}} =
             RoutingResponseCustody.defer(
               first.response.delivery_ref,
               first.lease_ref,
               1,
               "delivery_uncertain",
               "Slack's answer was lost."
             )

    assert {:ok, second} = RoutingResponseCustody.claim_next("delivery:routing:due-lease", 60)
    assert second.response.input_id == leased.id
    due!(first.response.id, next_attempt_at: at.(30))
    due!(second.response.id, lease_expires_at: at.(20))
    assert RoutingResponseCustody.next_due_at(since) == at.(20)

    due!(second.response.id, lease_expires_at: at.(45))
    assert RoutingResponseCustody.next_due_at(since) == at.(30)

    # A moment already reached wakes nothing more: the lane takes it this poll.
    assert RoutingResponseCustody.next_due_at(at.(30)) == at.(45)
  end

  test "the current reaction owner can renew its opaque lease without spending an attempt" do
    entry = record_input!("Ev-reaction-renew")

    assert {:ok, _applied} =
             Admission.commit(context!(entry), reaction!("heart"), "decision:renew")

    assert {:ok, claim} = RoutingResponseCustody.claim_next("delivery:reaction:renew", 1)

    assert {:ok, renewed} =
             RoutingResponseCustody.renew(claim.response.delivery_ref, claim.lease_ref, 60)

    assert renewed.attempt_count == claim.response.attempt_count
    assert DateTime.compare(renewed.lease_expires_at, claim.response.lease_expires_at) == :gt

    assert RoutingResponseCustody.renew(claim.response.delivery_ref, "wrong-lease", 60) ==
             {:error, :routing_response_lease_lost}
  end

  test "ignore creates no delivery outbox row" do
    entry = record_input!("Ev-ignore-custody")

    assert {:ok, ignored} =
             Admission.commit(context!(entry), ignore!(), "decision:ignore-custody")

    assert ignored.entry.status == :decided
    refute Repo.get_by(RoutingResponse, input_id: entry.id)
    assert Repo.aggregate(RoutingResponse, :count) == 0
  end

  test "invalid custody references are rejected before touching the queue" do
    assert RoutingResponseCustody.claim_next("", 60) ==
             {:error, {:invalid_routing_response, :worker_ref}}

    assert RoutingResponseCustody.request(:invalid) ==
             {:error, {:invalid_routing_response, :request}}
  end

  test "the database requires an emoji name in every durable reaction document" do
    entry = record_input!("Ev-reaction-document-constraint")

    assert {:ok, _applied} =
             Admission.commit(context!(entry), reaction!("eyes"), "decision:document-constraint")

    reaction = Repo.get_by!(RoutingResponse, input_id: entry.id)

    error =
      assert_raise Postgrex.Error, fn ->
        Repo.query!("UPDATE delivery_routing_responses SET document = '{}' WHERE id = $1", [
          Ecto.UUID.dump!(reaction.id)
        ])
      end

    assert error.postgres.constraint == "delivery_routing_response_document_valid"
  end

  defp due!(response_id, fields) do
    {1, nil} =
      Repo.update_all(from(response in RoutingResponse, where: response.id == ^response_id),
        set: fields
      )
  end

  defp record_input!(
         event_ref,
         execution_mode \\ :live,
         message_ref \\ "1787832001.000200",
         text \\ "Please acknowledge this input.",
         options \\ []
       ) do
    assert {:ok, input} =
             Input.new(%{
               actor: %{kind: :user, ref: "U123"},
               channel_ref: Keyword.get(options, :channel, "C456"),
               content: %{"text" => text},
               event_kind: :message,
               event_ref: event_ref,
               message_ref: message_ref,
               occurred_at: @now,
               revision: 1,
               thread_ref: Keyword.get(options, :thread, "1787832000.000100"),
               workspace_ref: "TREACTIONCUSTODY"
             })

    assert {:ok, %{entry: entry, status: :recorded}} =
             Inbox.record(input, execution_mode: execution_mode)

    entry
  end

  defp context!(entry) do
    assert {:ok, context} =
             Admission.context(Inbox.ref(entry),
               now: @now,
               continuation_window: 30 * 60,
               history_window: 30 * 24 * 60 * 60,
               candidate_limit: 8,
               lease_ref: nil
             )

    context
  end

  defp reaction!(emoji_name) do
    assert {:ok, decision} =
             Decision.parse(%{
               "action" => "react",
               "episode_ref" => nil,
               "messages" => nil,
               "reactions" => [emoji_name],
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "Acknowledge the source item without starting work.",
               "work_class" => nil
             })

    decision
  end

  defp quick_reply!(messages, reactions \\ nil) do
    assert {:ok, decision} =
             Decision.parse(%{
               "action" => "quick_reply",
               "episode_ref" => nil,
               "messages" => List.wrap(messages),
               "reactions" => reactions,
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "A greeting needs a short answer, not work.",
               "work_class" => nil
             })

    decision
  end

  defp ignore! do
    assert {:ok, decision} =
             Decision.parse(%{
               "action" => "ignore",
               "episode_ref" => nil,
               "messages" => nil,
               "reactions" => nil,
               "relation" => "unrelated",
               "repository" => nil,
               "repository_source" => nil,
               "reason" => "No response is needed.",
               "work_class" => nil
             })

    decision
  end
end
