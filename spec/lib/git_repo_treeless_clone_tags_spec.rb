# frozen_string_literal: true

require_relative "../support/git_repo_shared_examples"

RSpec.describe DockerManager::GitRepo do
  context "with git repo" do
    include_context "with git repo"

    context "with partial (treeless) clone" do
      let!(:clone_method) { GitHelpers::CLONE_TREELESS }
      let(:fetch_commit_count) { 3 }

      include_examples "git repo tag and url tracking"
    end
  end
end
