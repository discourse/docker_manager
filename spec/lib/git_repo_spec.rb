# frozen_string_literal: true

require_relative "../support/git_repo_shared_examples"

RSpec.describe DockerManager::GitRepo do
  describe ".find_all" do
    subject(:all_repos) { described_class.find_all }

    it "returns a list of repos" do
      expect(all_repos).to be_present
    end

    it "contains the `docker_manager` and `discourse` repos" do
      expect(all_repos.map(&:name)).to include("discourse", "docker_manager")
    end
  end

  describe ".find" do
    it "does not find invalid repos" do
      expect(described_class.find(" NOT A REPO")).to be_blank
    end

    it "returns valid repos" do
      repo = described_class.find_all.first
      expect(repo.path).to be_present
    end
  end

  context "with git repo" do
    include_context "with git repo"

    context "with full clone" do
      let!(:clone_method) { GitHelpers::CLONE_FULL }
      let(:fetch_commit_count) { 3 }

      include_examples "common git repo tests"
    end

    context "with modern discourse-compatibility file" do
      let!(:clone_method) { GitHelpers::CLONE_SHALLOW }

      before do
        @before_local_repo_clone << ->(repo) do
          repo.commit(
            filename: ".discourse-compatibility",
            commits: [{ content: "<= 9000.0.0: twoPointFiveBranch", date: "2023-03-06T20:31:17Z" }],
          )
        end
      end

      it "works" do
        DockerManager::FallbackCompatibilityParser.expects(:find_compatible_resource).never
        expect(repo.tracking_ref).to eq("twoPointFiveBranch")
      end

      it "works even in old core" do
        Discourse
          .stubs(:find_compatible_resource)
          .with { |version_list| version_list.include?("<=") }
          .raises(ArgumentError)

        expect(repo.tracking_ref).to eq("twoPointFiveBranch")
      end
    end
  end
end
