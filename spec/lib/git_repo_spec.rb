# frozen_string_literal: true

require "docker_manager/git_repo"
require_relative "../support/git_helpers"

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

  describe "#core?" do
    it "is true only for the Discourse checkout" do
      expect(described_class.new(Rails.root.to_s)).to be_core
      expect(described_class.new("#{Rails.root}/plugins/docker_manager")).not_to be_core
    end
  end

  describe "#changed_files" do
    around do |example|
      Dir.mktmpdir do |dir|
        @dir = dir
        example.run
      end
    end

    def git(*args)
      Discourse::Utils.execute_command(
        "git",
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@x",
        *args,
        chdir: @dir,
      )
    end

    def commit(path)
      FileUtils.mkdir_p(File.dirname(File.join(@dir, path)))
      File.write(File.join(@dir, path), SecureRandom.hex)
      git("add", ".")
      git("commit", "-q", "-m", path)
      git("rev-parse", "HEAD").strip
    end

    it "lists paths changed since a commit" do
      git("init", "-q")
      first = commit("plugin.rb")
      commit("app/models/thing.rb")
      commit("assets/stylesheets/thing.scss")

      expect(described_class.new(@dir).changed_files(first)).to contain_exactly(
        "app/models/thing.rb",
        "assets/stylesheets/thing.scss",
      )
    end

    it "returns nil when the commit is unknown or missing" do
      git("init", "-q")
      commit("plugin.rb")
      repo = described_class.new(@dir)

      expect(repo.changed_files("0" * 40)).to be_nil
      expect(repo.changed_files(nil)).to be_nil
    end
  end

  context "with git repo" do
    def shallow_clone?
      clone_method == GitHelpers::CLONE_SHALLOW
    end

    subject(:repo) { described_class.new((@local_git_repo || shared_local_repo).path) }

    let!(:initial_branch) { "main" }

    before do
      @skip_update_remote = false
      @local_git_repo = @mutable_local_path = nil
      @before_local_repo_clone = []
      @after_local_repo_clone = []
      @after_remote_repo_clone = []
    end

    after { FileUtils.rm_rf(@mutable_local_path) if @mutable_local_path }

    def next_local_dir
      GitHelpers.cache.next_dir
    end

    def remote_cache_key
      Digest::SHA1.hexdigest(
        "#{initial_branch}-" + @before_local_repo_clone.map(&:source_location).flatten.join(","),
      )
    end

    def seed_remote_repo(repo)
      repo.commit(
        filename: "foo.txt",
        commits: [
          { content: "A", date: "2023-03-06T20:31:17Z" },
          {
            content: "B",
            date: "2023-03-06T21:08:52Z",
            tags: %w[v3.1.0.beta1 beta latest-release],
          },
          { content: "C", date: "2023-03-06T22:48:29Z" },
        ],
      )

      repo.create_branches("tests-passed")

      @before_local_repo_clone.each { |callback| callback.call(repo) }
    end

    def base_remote_repo
      GitHelpers::RemoteGitRepo.cached(initial_branch:, cache_key: remote_cache_key) do |repo|
        seed_remote_repo(repo)
      end
    end

    def target_remote_repo
      return base_remote_repo if @after_remote_repo_clone.empty?

      key = [remote_cache_key, @after_remote_repo_clone.map(&:source_location)]
      GitHelpers.cache.remotes[key] ||= begin
        remote =
          GitHelpers::RemoteGitRepo.new(initial_branch:, cache_key: remote_cache_key) do |repo|
            seed_remote_repo(repo)
          end
        begin
          @after_remote_repo_clone.each { |callback| callback.call(remote) }
        rescue StandardError
          remote.destroy
          raise
        end
        remote
      end
    end

    def base_local_repo
      key = [remote_cache_key, clone_method, @after_local_repo_clone.map(&:source_location)]
      GitHelpers.cache.base_locals[key] ||= begin
        local =
          base_remote_repo.create_local_clone(method: clone_method, destination: next_local_dir)
        @after_local_repo_clone.each { |callback| callback.call(local) }
        local
      end
    end

    def shared_local_repo
      key = [
        remote_cache_key,
        clone_method,
        @skip_update_remote,
        @after_local_repo_clone.map(&:source_location),
        @after_remote_repo_clone.map(&:source_location),
      ]

      GitHelpers.cache.locals[key] ||= begin
        remote = target_remote_repo
        local =
          base_local_repo.copy_to(
            next_local_dir,
            remote_url: @after_remote_repo_clone.empty? ? nil : remote.url,
          )
        described_class.new(local.path).update_remote! unless @skip_update_remote
        local
      end
    end

    def prepare_repos
      return if @local_git_repo

      remote = target_remote_repo
      @mutable_local_path = Dir.mktmpdir
      @local_git_repo =
        base_local_repo.copy_to(
          @mutable_local_path,
          remote_url: @after_remote_repo_clone.empty? ? nil : remote.url,
        )
    end

    def add_new_commits(remote_repo)
      remote_repo.commit(
        filename: "foo.txt",
        commits: [
          { content: "D", date: "2023-03-07T10:11:19Z" },
          {
            content: "E",
            date: "2023-03-07T12:58:29Z",
            tags: %w[v3.1.0.beta2 beta latest-release],
          },
          { content: "F", date: "2023-03-07T15:22:23Z" },
        ],
      )
      remote_repo.rebase(source_branch: "main", target_branch: "tests-passed")
    end

    shared_examples "common tests" do |shallow_clone|
      context "when tracking `tests-passed` branch" do
        before { @after_local_repo_clone << ->(local_repo) { local_repo.checkout("tests-passed") } }

        context "with `master` as initial branch" do
          let(:initial_branch) { "master" }

          it "does not detect a local `main` branch" do
            expect(repo.has_local_main?).to eq(false)
          end

          context "when tracking `master`" do
            before { @after_local_repo_clone << ->(local_repo) { local_repo.checkout("master") } }

            it "returns `origin/master` if a repo hasn't been renamed", :aggregate_failures do
              expect(repo.tracking_ref).to eq("origin/master")
              expect(repo.upstream_branch).to eq("origin/master")
            end

            it "returns `origin/main` for tracking_ref and `origin/master` for upstream_branch when renamed",
               :aggregate_failures do
              @after_remote_repo_clone << ->(remote_repo) do
                remote_repo.rename_branch(old_name: "master", new_name: "main")
              end

              expect(repo.tracking_ref).to eq("origin/main")
              expect(repo.upstream_branch).to eq("origin/master")
            end
          end
        end

        context "with `main` as current local branch" do
          before { @after_local_repo_clone << ->(local_repo) { local_repo.checkout("main") } }

          it "returns `origin/main` when pointing at `origin/main`", :aggregate_failures do
            expect(repo.tracking_ref).to eq("origin/main")
            expect(repo.upstream_branch).to eq("origin/main")
          end
        end

        describe "#upstream_branch_exist?" do
          it "returns false when upstream branch doesn't exist" do
            @after_remote_repo_clone << ->(remote_repo) do
              remote_repo.delete_branches("tests-passed")
            end
            expect(repo.upstream_branch_exist?).to eq(false)
          end
        end

        context "when local clone and origin are the same" do
          it "reports branch, commit, tag and status metadata", :aggregate_failures do
            expect(repo.has_local_main?).to eq(true)
            expect(repo.tracking_ref).to eq("origin/tests-passed")
            expect(repo.upstream_branch).to eq("origin/tests-passed")
            expect(repo.upstream_branch_exist?).to eq(true)
            expect(repo.detached_head?).to eq(false)
            expect(repo.latest_local_commit).to eq("16a1d8111ff1eb6e8fc1d1b973b4fd92cacbebcc")
            expect(repo.latest_origin_commit).to eq("16a1d8111ff1eb6e8fc1d1b973b4fd92cacbebcc")
            expect(repo.latest_local_commit_date).to eq("2023-03-06T22:48:29Z")
            expect(repo.latest_origin_commit_date).to eq("2023-03-06T22:48:29Z")
            expect(repo.commits_behind).to eq(0)

            unless shallow_clone
              expect(repo.latest_local_tag_version).to eq("latest-release +1")
              expect(repo.latest_origin_tag_version).to eq("v3.1.0.beta1 +1")
            end
          end

          context "with no tags" do
            before do
              @before_local_repo_clone << ->(repo) do
                repo.delete_tags("beta", "latest-release", "v3.1.0.beta1")
              end
            end

            it "returns nil for local and origin tag versions", :aggregate_failures do
              expect(repo.latest_local_tag_version).to be_nil
              expect(repo.latest_origin_tag_version).to be_nil
            end
          end

          context "with `beta` and version tags on HEAD~1", if: !shallow_clone do
            before { @before_local_repo_clone << ->(repo) { repo.delete_tags("latest-release") } }

            it "returns the version tag and ignores `beta`", :aggregate_failures do
              expect(repo.latest_local_tag_version).to eq("v3.1.0.beta1 +1")
              expect(repo.latest_origin_tag_version).to eq("v3.1.0.beta1 +1")
            end
          end

          describe "#update_remote!" do
            it "fetches the correct amount of new commits" do
              prepare_repos
              expect { repo.update_remote! }.to not_change { @local_git_repo.commit_count }
            end
          end
        end

        context "when origin has new commits" do
          before { @after_remote_repo_clone << method(:add_new_commits) }

          it "reports updated origin commits, dates, tags and commits behind",
             :aggregate_failures do
            expect(repo.latest_local_commit).to eq("16a1d8111ff1eb6e8fc1d1b973b4fd92cacbebcc")
            expect(repo.latest_origin_commit).to eq("44b4ef6472e902d767335c4b19d47fd7a079d7c3")
            expect(repo.latest_local_commit_date).to eq("2023-03-06T22:48:29Z")
            expect(repo.latest_origin_commit_date).to eq("2023-03-07T15:22:23Z")

            unless shallow_clone
              expect(repo.latest_local_tag_version).to eq("v3.1.0.beta1 +1")
              expect(repo.latest_origin_tag_version).to eq("v3.1.0.beta2 +1")
              expect(repo.commits_behind).to eq(3)
            end
          end

          describe "#update_remote!" do
            it "fetches the correct amount of new commits", :aggregate_failures do
              prepare_repos
              expect { repo.update_remote! }.to change { @local_git_repo.commit_count }.by(
                fetch_commit_count,
              )
              expect(repo.latest_origin_commit).to eq("44b4ef6472e902d767335c4b19d47fd7a079d7c3")

              unless shallow_clone
                expect(repo.latest_origin_tag_version).to eq("v3.1.0.beta2 +1")
                expect(repo.commits_behind).to eq(3)
              end
            end
          end
        end
      end

      context "when tracking `beta` tag" do
        before do
          @after_local_repo_clone << ->(local_repo) do
            unless shallow_clone?
              local_repo.checkout("beta")
              # Mimics the behavior of `web.template.yml` where we store the value of the `$version` variable
              # as a user-defined config value in git.
              # See https://github.com/discourse/discourse_docker/blob/main/templates/web.template.yml
              local_repo.git("config user.discourse-version beta")
            end
          end
        end

        context "with missing `main` branch" do
          let(:initial_branch) { "master" }

          it "doesn't detect the branch" do
            expect(repo.has_local_main?).to eq(false)
          end
        end

        context "when local clone and origin are the same" do
          it "reports detached tag tracking metadata", :aggregate_failures do
            expect(repo.has_local_main?).to eq(true)
            expect(repo.commits_behind).to eq(0)

            unless shallow_clone
              expect(repo.tracking_ref).to eq("beta")
              expect(repo.upstream_branch).to be_nil
              expect(repo.upstream_branch_exist?).to eq(false)
              expect(repo.detached_head?).to eq(true)
              expect(repo.latest_local_commit).to eq("e43b6978c22ea3aeafbcf96c6e4fff5af0b7da29")
              expect(repo.latest_origin_commit).to eq("e43b6978c22ea3aeafbcf96c6e4fff5af0b7da29")
              expect(repo.latest_local_commit_date).to eq("2023-03-06T21:08:52Z")
              expect(repo.latest_origin_commit_date).to eq("2023-03-06T21:08:52Z")
              expect(repo.latest_local_tag_version).to eq("latest-release")
              expect(repo.latest_origin_tag_version).to eq("v3.1.0.beta1")
            end
          end

          describe "#update_remote!" do
            it "fetches the correct amount of new commits" do
              prepare_repos
              expect { repo.update_remote! }.to not_change { @local_git_repo.commit_count }
            end
          end
        end

        context "when origin has new commits" do
          before { @after_remote_repo_clone << method(:add_new_commits) }

          it "reports updated tag commits, dates, versions and commits behind",
             :aggregate_failures,
             if: !shallow_clone do
            expect(repo.latest_local_commit).to eq("e43b6978c22ea3aeafbcf96c6e4fff5af0b7da29")
            expect(repo.latest_origin_commit).to eq("bebd76be58db951fac6abc8d4d0746951fcd1082")
            expect(repo.latest_local_commit_date).to eq("2023-03-06T21:08:52Z")
            expect(repo.latest_origin_commit_date).to eq("2023-03-07T12:58:29Z")
            expect(repo.latest_local_tag_version).to eq("v3.1.0.beta1")
            expect(repo.latest_origin_tag_version).to eq("v3.1.0.beta2")
            expect(repo.commits_behind).to eq(3)
          end

          describe "#update_remote!" do
            it "fetches the correct amount of new commits", :aggregate_failures do
              prepare_repos
              expect { repo.update_remote! }.to change { @local_git_repo.commit_count }.by(
                fetch_commit_count,
              )

              unless shallow_clone
                expect(repo.latest_origin_commit).to eq("bebd76be58db951fac6abc8d4d0746951fcd1082")
                expect(repo.latest_origin_tag_version).to eq("v3.1.0.beta2")
                expect(repo.commits_behind).to eq(3)
              end
            end
          end
        end
      end

      context "when tracking deleted branch" do
        before do
          @before_local_repo_clone << ->(repo) do
            repo.delete_tags("beta")
            repo.create_branches("beta")
          end
          @after_local_repo_clone << ->(local_repo) { local_repo.checkout("beta") }
          @after_remote_repo_clone << ->(remote_repo) do
            remote_repo.delete_branches("beta")
            remote_repo.in_working_directory do |git|
              git.call("tag -m 'latest beta release' -a beta latest-release^{}")
              git.call("push origin beta")
            end
          end
        end

        it "handles missing upstream branch metadata", :aggregate_failures do
          expect(repo.latest_local_commit).to eq("16a1d8111ff1eb6e8fc1d1b973b4fd92cacbebcc")
          expect(repo.latest_local_commit_date).to eq("2023-03-06T22:48:29Z")
          expect(repo.latest_origin_tag_version).to be_nil
          expect(repo.commits_behind).to eq(0)

          unless shallow_clone
            expect(repo.latest_origin_commit).to be_nil
            expect(repo.latest_origin_commit_date).to be_nil
            expect(repo.latest_local_tag_version).to eq("latest-release +1")
          end
        end
      end

      describe "#url" do
        before { @skip_update_remote = true }

        it "normalizes GitHub SSH URLs and leaves other URLs unmodified", :aggregate_failures do
          {
            "https://github.com/discourse/example.git" =>
              "https://github.com/discourse/example.git",
            "git@github.com:discourse/example.git" => "https://github.com/discourse/example.git",
            "https://example.com/discourse.git" => "https://example.com/discourse.git",
            "git@example.com:discourse.git" => "git@example.com:discourse.git",
          }.each do |remote_url, expected_url|
            shared_local_repo.git("remote set-url origin #{remote_url}")
            expect(described_class.new(shared_local_repo.path).url).to eq(expected_url)
          end
        end
      end
    end

    context "with full clone" do
      let!(:clone_method) { GitHelpers::CLONE_FULL }
      let(:fetch_commit_count) { 3 }

      include_examples "common tests"
    end

    context "with shallow clone" do
      let!(:clone_method) { GitHelpers::CLONE_SHALLOW }
      let(:fetch_commit_count) { 1 }

      include_examples "common tests", true
    end

    context "with partial (treeless) clone" do
      let!(:clone_method) { GitHelpers::CLONE_TREELESS }
      let(:fetch_commit_count) { 3 }

      include_examples "common tests"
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
