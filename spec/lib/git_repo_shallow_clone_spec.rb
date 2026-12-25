# frozen_string_literal: true

require_relative "../support/git_repo_shared_examples"

RSpec.describe DockerManager::GitRepo do
  context "with git repo" do
    include_context "with git repo"

    context "with shallow clone" do
      let!(:clone_method) { GitHelpers::CLONE_SHALLOW }
      let(:fetch_commit_count) { 1 }

      include_examples "common git repo tests", true
    end
  end
end
