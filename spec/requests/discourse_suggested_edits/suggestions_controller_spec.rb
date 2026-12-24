# frozen_string_literal: true

RSpec.describe DiscourseSuggestedEdits::SuggestionsController do
  fab!(:category)
  fab!(:tag)
  fab!(:suggest_group, :group)
  fab!(:review_group, :group)
  fab!(:suggester) { Fabricate(:user, groups: [suggest_group]) }
  fab!(:reviewer) { Fabricate(:user, groups: [review_group]) }
  fab!(:moderator)
  fab!(:admin)
  fab!(:topic) { Fabricate(:topic, category: category, tags: [tag]) }
  fab!(:first_post) do
    Fabricate(:post, topic: topic, post_number: 1, raw: "Original content here.\n")
  end

  before do
    SiteSetting.suggested_edits_enabled = true
    SiteSetting.suggested_edits_suggest_groups = suggest_group.id.to_s
    SiteSetting.suggested_edits_review_groups = review_group.id.to_s
    SiteSetting.suggested_edits_included_categories = category.id.to_s
  end

  def create_suggestion!(user:, raw: "Suggested content.\n", reason: nil, post: first_post)
    suggestion =
      Fabricate(
        :suggested_edit,
        post: post,
        user: user,
        raw_suggestion: raw,
        base_post_version: post.version,
        reason: reason,
      )

    DiscourseSuggestedEdits::ChangeExtractor
      .call(original_raw: post.raw, new_raw: raw)
      .each { |change| Fabricate(:suggested_edit_change, suggested_edit: suggestion, **change) }

    suggestion
  end

  def review_update(messages)
    messages.find { |message| message.data[:type] == "suggested_edits_changed" }
  end

  def resolved_update(messages)
    messages.find { |message| message.data[:type] == "suggested_edit_resolved" }
  end

  describe "#create" do
    it "requires login" do
      post "/suggested-edits/suggestions.json",
           params: {
             post_id: first_post.id,
             raw: "New content",
           }

      expect(response.status).to eq(403)
    end

    it "creates a suggestion for authorized users" do
      sign_in(suggester)

      messages =
        MessageBus.track_publish("/suggested-edits/topic/#{topic.id}") do
          post "/suggested-edits/suggestions.json",
               params: {
                 post_id: first_post.id,
                 raw: "New content here.\n",
                 reason: "Improved wording",
               }
        end

      expect(response.status).to eq(201)
      json = response.parsed_body
      expect(json.dig("suggested_edit", "raw_suggestion")).to eq("New content here.\n")
      expect(json.dig("suggested_edit", "reason")).to eq("Improved wording")
      expect(json.dig("suggested_edit", "changes").length).to eq(1)

      expect(messages.length).to eq(1)
      expect(review_update(messages).data[:pending_count]).to eq(1)
      expect(review_update(messages).user_ids).to eq([first_post.user_id])
      expect(review_update(messages).group_ids).to match_array(
        [review_group.id, Group::AUTO_GROUPS[:admins]],
      )
      expect(review_update(messages).user_ids).not_to include(suggester.id)
    end

    it "rejects if raw is same as original" do
      sign_in(suggester)

      post "/suggested-edits/suggestions.json",
           params: {
             post_id: first_post.id,
             raw: first_post.raw,
           }

      expect(response.status).to eq(400)
    end

    it "rejects duplicate pending suggestions" do
      sign_in(suggester)

      post "/suggested-edits/suggestions.json",
           params: {
             post_id: first_post.id,
             raw: "New content.\n",
           }
      expect(response.status).to eq(201)

      post "/suggested-edits/suggestions.json",
           params: {
             post_id: first_post.id,
             raw: "Another new content.\n",
           }

      expect(response.status).to eq(400)
    end

    it "rejects oversized raw payloads" do
      sign_in(suggester)
      oversized_raw = "a" * (SiteSetting.max_post_length + 1)

      post "/suggested-edits/suggestions.json",
           params: {
             post_id: first_post.id,
             raw: oversized_raw,
           }

      expect(response.status).to eq(400)
      expect(response.parsed_body["errors"]).to include(
        "Raw #{
          I18n.t(
            "errors.messages.too_long_validation",
            count: SiteSetting.max_post_length,
            length: oversized_raw.length,
          )
        }",
      )
    end

    describe "create and revise rate limits" do
      before do
        RateLimiter.enable
        SiteSetting.suggested_edits_max_creates_per_minute = 1
        SiteSetting.suggested_edits_max_revisions_per_minute = 1
      end

      after { RateLimiter.disable }

      it "rate limits suggestion creation per user" do
        limited_user = Fabricate(:user, groups: [suggest_group])
        second_topic = Fabricate(:topic, category: category, tags: [tag])
        second_post = Fabricate(:post, topic: second_topic, post_number: 1, raw: "Second post.\n")

        sign_in(limited_user)

        post "/suggested-edits/suggestions.json",
             params: {
               post_id: first_post.id,
               raw: "First suggestion.\n",
             }
        expect(response.status).to eq(201)

        post "/suggested-edits/suggestions.json",
             params: {
               post_id: second_post.id,
               raw: "Second suggestion.\n",
             }

        expect(response.status).to eq(429)
        expect(response.headers["Retry-After"]).to be_present
      end
    end
  end

  describe "#update" do
    context "with a pending suggestion" do
      fab!(:suggestion) { create_suggestion!(user: suggester) }

      it "allows the suggester to revise" do
        sign_in(suggester)

        put "/suggested-edits/suggestions/#{suggestion.id}.json",
            params: {
              raw: "Revised content.\n",
            }

        expect(response.status).to eq(200)
        expect(response.parsed_body.dig("suggested_edit", "raw_suggestion")).to eq(
          "Revised content.\n",
        )
      end

      it "rejects overlong reasons" do
        sign_in(suggester)

        put "/suggested-edits/suggestions/#{suggestion.id}.json",
            params: {
              raw: "Revised content.\n",
              reason: "a" * 1001,
            }

        expect(response.status).to eq(400)
        expect(response.parsed_body["errors"].first).to include("too long")
      end
    end

    describe "create and revise rate limits" do
      before do
        RateLimiter.enable
        SiteSetting.suggested_edits_max_creates_per_minute = 1
        SiteSetting.suggested_edits_max_revisions_per_minute = 1
      end

      after { RateLimiter.disable }

      it "rate limits suggestion revisions per user" do
        limited_user = Fabricate(:user, groups: [suggest_group])
        suggestion = create_suggestion!(user: limited_user)

        sign_in(limited_user)

        put "/suggested-edits/suggestions/#{suggestion.id}.json",
            params: {
              raw: "First revision.\n",
            }
        expect(response.status).to eq(200)

        put "/suggested-edits/suggestions/#{suggestion.id}.json",
            params: {
              raw: "Second revision.\n",
            }

        expect(response.status).to eq(429)
        expect(response.headers["Retry-After"]).to be_present
      end
    end
  end

  describe "#destroy" do
    fab!(:suggestion) { create_suggestion!(user: suggester) }

    it "returns 204 on success" do
      sign_in(suggester)

      delete "/suggested-edits/suggestions/#{suggestion.id}.json"

      expect(response.status).to eq(204)
    end

    it "returns 404 when suggestion does not exist" do
      sign_in(suggester)

      delete "/suggested-edits/suggestions/0.json"

      expect(response.status).to eq(404)
    end

    it "returns 403 when user cannot update the suggestion" do
      sign_in(reviewer)

      delete "/suggested-edits/suggestions/#{suggestion.id}.json"

      expect(response.status).to eq(403)
    end

    it "returns 409 when suggestion is not pending" do
      suggestion.update!(status: :dismissed)
      sign_in(suggester)

      delete "/suggested-edits/suggestions/#{suggestion.id}.json"

      expect(response.status).to eq(409)
    end
  end

  describe "#index" do
    fab!(:suggestion) { create_suggestion!(user: suggester) }

    it "lists pending suggestions for reviewers" do
      sign_in(reviewer)

      get "/suggested-edits/suggestions.json", params: { post_id: first_post.id }

      expect(response.status).to eq(200)
      expect(response.parsed_body.fetch("suggested_edits").length).to eq(1)
      expect(response.parsed_body.dig("suggested_edits", 0)).not_to have_key("rendered_preview")
    end

    it "lists own suggestions for suggesters" do
      sign_in(suggester)

      get "/suggested-edits/suggestions.json", params: { post_id: first_post.id }

      expect(response.status).to eq(200)
      expect(response.parsed_body.fetch("suggested_edits").length).to eq(1)
    end
  end

  describe "#show" do
    fab!(:suggestion) { create_suggestion!(user: suggester) }

    it "returns the suggestion for reviewers" do
      sign_in(reviewer)

      get "/suggested-edits/suggestions/#{suggestion.id}.json"

      expect(response.status).to eq(200)
      expect(response.parsed_body.dig("suggested_edit", "id")).to eq(suggestion.id)
      expect(response.parsed_body.dig("suggested_edit", "changes")).to be_present
    end

    it "returns the suggestion for the suggester" do
      sign_in(suggester)

      get "/suggested-edits/suggestions/#{suggestion.id}.json"

      expect(response.status).to eq(200)
    end

    it "includes the rendered preview for reviewers who request it" do
      sign_in(reviewer)

      get "/suggested-edits/suggestions/#{suggestion.id}.json",
          params: {
            include_rendered_preview: true,
          }

      expect(response.status).to eq(200)
      preview = response.parsed_body.dig("suggested_edit", "rendered_preview")
      expect(preview["available"]).to eq(true)
      expect(preview.keys).to contain_exactly("available", "changes", "gaps")
      expect(preview["changes"].map { |change| change["id"] }).to eq(
        suggestion.edit_changes.pluck(:id),
      )
      change = preview["changes"].sole
      expect(change["available"]).to eq(true)
      expect(change["inline"]).to include("inline-diff")
      expect(change["side_by_side"]).to include("revision-content --current")
      expect(change.keys).to contain_exactly("id", "available", "inline", "side_by_side")
    end

    it "uses existing raw hunk fields when a per-change preview is unavailable" do
      sign_in(reviewer)

      stub_const(DiscourseSuggestedEdits::RenderedPreview, :MAX_CANDIDATE_COOKS, 0) do
        get "/suggested-edits/suggestions/#{suggestion.id}.json",
            params: {
              include_rendered_preview: true,
            }
      end

      expect(response.status).to eq(200)
      payload = response.parsed_body["suggested_edit"]
      change = suggestion.edit_changes.sole
      expect(payload["rendered_preview"]).to eq(
        "available" => true,
        "changes" => [
          { "id" => change.id, "available" => false, "unavailable_reason" => "too_complex" },
        ],
        "gaps" => [],
      )
      expect(payload["changes"].sole).to include(
        "id" => change.id,
        "before_text" => change.before_text,
        "after_text" => change.after_text,
      )
    end

    it "reports a globally unavailable preview when the post raw changes without a version bump" do
      first_post.update_columns(raw: "A different published post.")
      sign_in(reviewer)

      get "/suggested-edits/suggestions/#{suggestion.id}.json",
          params: {
            include_rendered_preview: true,
          }

      expect(response.status).to eq(200)
      expect(response.parsed_body.dig("suggested_edit", "rendered_preview")).to eq(
        "available" => false,
        "unavailable_reason" => "post_changed",
      )
    end

    it "reports a globally unavailable preview for unsupported raw HTML posts" do
      first_post.update_columns(cook_method: Post.cook_methods[:raw_html])
      sign_in(reviewer)

      get "/suggested-edits/suggestions/#{suggestion.id}.json",
          params: {
            include_rendered_preview: true,
          }

      expect(response.status).to eq(200)
      expect(response.parsed_body.dig("suggested_edit", "rendered_preview")).to eq(
        "available" => false,
        "unavailable_reason" => "unsupported_post",
      )
    end

    it "omits the rendered preview unless requested" do
      sign_in(reviewer)

      get "/suggested-edits/suggestions/#{suggestion.id}.json"

      expect(response.parsed_body["suggested_edit"]).not_to have_key("rendered_preview")
    end

    it "omits the rendered preview for suggesters who cannot review" do
      sign_in(suggester)

      get "/suggested-edits/suggestions/#{suggestion.id}.json",
          params: {
            include_rendered_preview: true,
          }

      expect(response.status).to eq(200)
      expect(response.parsed_body["suggested_edit"]).not_to have_key("rendered_preview")
    end

    it "reports a not_pending preview for resolved suggestions" do
      suggestion.update!(status: :applied)
      sign_in(reviewer)

      get "/suggested-edits/suggestions/#{suggestion.id}.json",
          params: {
            include_rendered_preview: true,
          }

      expect(response.status).to eq(200)
      preview = response.parsed_body.dig("suggested_edit", "rendered_preview")
      expect(preview["available"]).to eq(false)
      expect(preview["unavailable_reason"]).to eq("not_pending")
    end

    it "serializes exact context gaps alongside existing hunk context fields" do
      context_post =
        Fabricate(
          :post,
          topic: Fabricate(:topic, category: category, tags: [tag]),
          post_number: 1,
          raw:
            "Lead paragraph before the change.\n\nOriginal content here.\n\nTrailing paragraph after the change.\n",
        )
      context_suggestion =
        Fabricate(
          :suggested_edit,
          post: context_post,
          user: suggester,
          raw_suggestion:
            "Lead paragraph before the change.\n\nUpdated content here.\n\nTrailing paragraph after the change.\n",
          base_post_version: context_post.version,
        )

      DiscourseSuggestedEdits::ChangeExtractor
        .call(original_raw: context_post.raw, new_raw: context_suggestion.raw_suggestion)
        .each do |change|
          Fabricate(:suggested_edit_change, suggested_edit: context_suggestion, **change)
        end

      sign_in(reviewer)

      get "/suggested-edits/suggestions/#{context_suggestion.id}.json",
          params: {
            include_rendered_preview: true,
          }

      expect(response.status).to eq(200)
      change = response.parsed_body.dig("suggested_edit", "changes", 0)
      expect(response.parsed_body.dig("suggested_edit", "rendered_preview", "gaps")).to eq(
        [
          {
            "id" => "start-#{change["id"]}",
            "before_change_id" => change["id"],
            "after_change_id" => nil,
            "raw" => "Lead paragraph before the change.\n\n",
            "html" => "<p>Lead paragraph before the change.</p>",
          },
          {
            "id" => "#{change["id"]}-end",
            "before_change_id" => nil,
            "after_change_id" => change["id"],
            "raw" => "\nTrailing paragraph after the change.\n",
            "html" => "<p>Trailing paragraph after the change.</p>",
          },
        ],
      )
      expect(change["preview_context_before"]).to include("Lead paragraph before the change.")
      expect(change["preview_context_after"]).to include("Trailing paragraph after the change.")
      expect(change["context_before"]).to include("Lead paragraph before the change.")
      expect(change["context_after"]).to include("Trailing paragraph after the change.")
      expect(change["preview_context_before"]).to end_with("\n\n")
      expect(change["preview_context_after"]).to start_with("\n")
      expect(change["context_before"]).to end_with("\n\n")
      expect(change["context_after"]).to start_with("\n")
    end

    describe "rendered preview rate limiting" do
      before { RateLimiter.enable }
      after { RateLimiter.disable }

      it "rate limits preview renders per reviewer" do
        preview_reviewer = Fabricate(:user, groups: [review_group])
        sign_in(preview_reviewer)

        stub_const(described_class, :RENDERED_PREVIEW_MAX_PER_MINUTE, 1) do
          get "/suggested-edits/suggestions/#{suggestion.id}.json",
              params: {
                include_rendered_preview: true,
              }
          expect(response.status).to eq(200)

          get "/suggested-edits/suggestions/#{suggestion.id}.json",
              params: {
                include_rendered_preview: true,
              }

          expect(response.status).to eq(429)
          expect(response.headers["Retry-After"]).to be_present
        end
      end

      it "does not rate limit show requests without a rendered preview" do
        preview_reviewer = Fabricate(:user, groups: [review_group])
        sign_in(preview_reviewer)

        stub_const(described_class, :RENDERED_PREVIEW_MAX_PER_MINUTE, 1) do
          2.times do
            get "/suggested-edits/suggestions/#{suggestion.id}.json"
            expect(response.status).to eq(200)
          end
        end
      end

      it "does not rate limit preview requests from users who cannot review" do
        sign_in(suggester)

        stub_const(described_class, :RENDERED_PREVIEW_MAX_PER_MINUTE, 1) do
          2.times do
            get "/suggested-edits/suggestions/#{suggestion.id}.json",
                params: {
                  include_rendered_preview: true,
                }

            expect(response.status).to eq(200)
            expect(response.parsed_body["suggested_edit"]).not_to have_key("rendered_preview")
          end
        end
      end
    end
  end

  describe "#apply" do
    fab!(:suggestion) { create_suggestion!(user: suggester, raw: "New content here.\n") }

    it "applies accepted changes and attributes the edit to the suggester" do
      sign_in(reviewer)
      change_ids = suggestion.edit_changes.pluck(:id)

      messages =
        MessageBus.track_publish("/suggested-edits/topic/#{topic.id}") do
          put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
              params: {
                accepted_change_ids: change_ids,
              }
        end

      expect(response.status).to eq(204)
      expect(suggestion.reload).to be_applied
      expect(first_post.reload.raw).to eq("New content here.")
      expect(first_post.last_editor_id).to eq(suggester.id)
      expect(messages.length).to eq(2)
      expect(review_update(messages).data[:pending_count]).to eq(0)
      expect(review_update(messages).user_ids).to eq([first_post.user_id])
      expect(review_update(messages).group_ids).to match_array(
        [review_group.id, Group::AUTO_GROUPS[:admins]],
      )
      expect(resolved_update(messages).user_ids).to eq([suggester.id])
      expect(resolved_update(messages).group_ids).to be_nil
    end

    it "allows post author to apply" do
      sign_in(first_post.user)

      put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
          params: {
            accepted_change_ids: suggestion.edit_changes.pluck(:id),
          }

      expect(response.status).to eq(204)
    end

    it "rejects apply when no changes are selected" do
      sign_in(reviewer)

      put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
          params: {
            accepted_change_ids: [],
          }

      expect(response.status).to eq(400)
    end

    it "rejects apply when the suggestion is stale" do
      suggestion.post.update_column(:version, suggestion.post.version + 1)
      sign_in(reviewer)

      put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
          params: {
            accepted_change_ids: suggestion.edit_changes.pluck(:id),
          }

      expect(response.status).to eq(409)
      expect(suggestion.reload).to be_stale
    end

    it "rejects apply when the suggestion is no longer pending" do
      suggestion.update!(status: :dismissed)
      sign_in(reviewer)

      put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
          params: {
            accepted_change_ids: suggestion.edit_changes.pluck(:id),
          }

      expect(response.status).to eq(409)
    end

    it "applies with change_overrides replacing the after_text" do
      sign_in(reviewer)
      change = suggestion.edit_changes.first

      put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
          params: {
            accepted_change_ids: [change.id],
            change_overrides: {
              change.id.to_s => "Custom reviewer text.\n",
            },
          }

      expect(response.status).to eq(204)
      expect(first_post.reload.raw).to eq("Custom reviewer text.")
    end

    context "when the post is staff-locked" do
      before { first_post.update!(locked_by_id: moderator.id) }

      it "does not let a non-staff reviewer apply" do
        sign_in(reviewer)

        expect {
          put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
              params: {
                accepted_change_ids: suggestion.edit_changes.pluck(:id),
              }
        }.not_to change { first_post.reload.raw }

        expect(response.status).to eq(403)
        expect(suggestion.reload).to be_pending
      end

      it "lets an admin apply" do
        sign_in(admin)

        put "/suggested-edits/suggestions/#{suggestion.id}/apply.json",
            params: {
              accepted_change_ids: suggestion.edit_changes.pluck(:id),
            }

        expect(response.status).to eq(204)
        expect(first_post.reload.raw).to eq("New content here.")
        expect(suggestion.reload).to be_applied
      end
    end
  end

  describe "#dismiss" do
    fab!(:suggestion) { create_suggestion!(user: suggester) }

    it "returns 204 on success" do
      sign_in(reviewer)

      put "/suggested-edits/suggestions/#{suggestion.id}/dismiss.json"

      expect(response.status).to eq(204)
    end

    it "returns 404 when suggestion does not exist" do
      sign_in(reviewer)

      put "/suggested-edits/suggestions/0/dismiss.json"

      expect(response.status).to eq(404)
    end

    it "returns 403 when user cannot review the suggestion" do
      sign_in(suggester)

      put "/suggested-edits/suggestions/#{suggestion.id}/dismiss.json"

      expect(response.status).to eq(403)
    end

    it "dismisses stale suggestions" do
      suggestion.update!(status: :stale)
      sign_in(reviewer)

      put "/suggested-edits/suggestions/#{suggestion.id}/dismiss.json"

      expect(response.status).to eq(204)
      expect(suggestion.reload).to be_dismissed
    end

    it "rejects dismiss when the suggestion is resolved" do
      suggestion.update!(status: :applied)
      sign_in(reviewer)

      put "/suggested-edits/suggestions/#{suggestion.id}/dismiss.json"

      expect(response.status).to eq(409)
    end
  end
end
