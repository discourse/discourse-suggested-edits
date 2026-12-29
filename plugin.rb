# frozen_string_literal: true

# name: discourse-suggested-edits
# about: Migration notice for the bundled Suggested Edits plugin.
# meta_topic_id: 398691
# authors: Discourse
# url: https://github.com/discourse/discourse-suggested-edits

after_initialize do
  class ProblemCheck::SuggestedEditsPluginBundled < ProblemCheck
    def call
      return no_problem unless Discourse.plugins_by_name.key?("suggested-edits")

      problem
    end
  end

  register_problem_check ProblemCheck::SuggestedEditsPluginBundled
end
