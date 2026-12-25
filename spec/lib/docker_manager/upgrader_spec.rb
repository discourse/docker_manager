# frozen_string_literal: true

require "docker_manager/git_repo"
require "docker_manager/upgrader"

RSpec.describe DockerManager::Upgrader do
  subject(:upgrader) { described_class.new(user.id, repo, from_version) }

  fab!(:user, :admin)

  let(:repo_path) { Rails.root.to_s }
  let(:from_version) { "2025.12" }
  let(:repo) do
    instance_double(
      DockerManager::GitRepo,
      path: repo_path,
      name: "discourse",
      start_upgrading: true,
      stop_upgrading: true,
      latest_local_commit: "2025.12",
      tracking_ref: "origin/main",
      upstream_branch: "origin/main",
      has_local_main?: true,
      detached_head?: false,
      core?: true,
      changed_files: [],
    )
  end

  describe "#web_server" do
    context "when unicorn is running" do
      before do
        allow_any_instance_of(Kernel).to receive(:`).with("pgrep -f '^unicorn[^_]'").and_return(
          "1234",
        )
      end

      it "uses UnicornAdapter" do
        expect(upgrader.web_server).to be_a_kind_of(DockerManager::UnicornAdapter)
      end
    end

    context "when pitchfork is running" do
      before do
        allow_any_instance_of(Kernel).to receive(:`).with("pgrep -f '^unicorn[^_]'").and_return("")
      end

      it "uses PitchforkAdapter" do
        expect(upgrader.web_server).to be_a_kind_of(DockerManager::PitchforkAdapter)
      end
    end
  end

  describe ".available_memory" do
    it "reads MemAvailable from /proc/meminfo" do
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with("/proc/meminfo").and_return(
        "MemTotal:        3995632 kB\nMemAvailable:    1992604 kB\n",
      )

      expect(described_class.available_memory).to eq(1_992_604 * 1024)
    end

    it "is nil where there is no /proc/meminfo" do
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with("/proc/meminfo").and_raise(Errno::ENOENT)

      expect(described_class.available_memory).to be_nil
    end
  end

  describe "#upgrade" do
    let(:launcher_pid) { 1000 }
    let(:master_pid) { 1001 }
    let(:workers) { [2001, 2002, 2003] }

    before do
      allow_any_instance_of(Kernel).to receive(:`).with(/pgrep/).and_return("")
      allow(Open3).to receive(:popen2e).and_yield([], [], OpenStruct.new(value: 0))
      allow(DockerManager::BaseImage).to receive(:outdated?).and_return(false)
      allow(described_class).to receive(:available_memory).and_return(512.megabytes)
      allow(upgrader.web_server).to receive_messages(
        launcher_pid:,
        master_pid:,
        workers:,
        scale_down_workers: nil,
        reload: nil,
        clear_restart_flag: nil,
        scale_up_workers: nil,
      )
    end

    context "when a repo fails to start upgrading" do
      before { allow(repo).to receive(:start_upgrading).and_return(false) }

      it "aborts the upgrade" do
        expect { upgrader.upgrade }.not_to change { Discourse.redis.get(upgrader.logs_key) }
      end
    end

    context "when not enough workers are running" do
      let(:workers) { [2001] }

      it "raises an error" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error("Not enough workers")
      end
    end

    context "when launcher process is missing" do
      let(:launcher_pid) { 0 }

      it "raises an error" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error("No Pitchfork master or launcher")
      end
    end

    context "when master process is missing" do
      let(:master_pid) { 0 }

      it "raises an error" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error("No Pitchfork master or launcher")
      end
    end

    context "when the base image is out of date" do
      before { allow(DockerManager::BaseImage).to receive(:outdated?).and_return(true) }

      it "aborts before it changes anything" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error("Base image is out of date")
        expect(upgrader.find_logs).to include("ABORTING")
        expect(upgrader.web_server).not_to have_received(:reload)
        expect(Open3).not_to have_received(:popen2e)
      end
    end

    context "when the base image version cannot be read" do
      before do
        allow(DockerManager::BaseImage).to receive(:outdated?).and_raise(
          Discourse::Utils::CommandError.new("git fetch failed"),
        )
      end

      it "aborts before it changes anything" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error(Discourse::Utils::CommandError)
        expect(upgrader.web_server).not_to have_received(:reload)
        expect(Open3).not_to have_received(:popen2e)
      end
    end

    context "with valid configuration" do
      it "scales down workers" do
        upgrader.upgrade
        expect(upgrader.web_server).to have_received(:scale_down_workers).with(2)
      end

      it "reloads the web server to free memory" do
        upgrader.upgrade
        expect(upgrader.web_server).to have_received(:reload).twice
      end

      it "runs git fetch and reset commands" do
        upgrader.upgrade
        expect(Open3).to have_received(:popen2e).with(a_kind_of(Hash), /git fetch/).ordered
        expect(Open3).to have_received(:popen2e).with(a_kind_of(Hash), /git reset --hard/).ordered
      end

      it "runs bundle install" do
        upgrader.upgrade
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /bundle install --retry 3 --jobs 4/,
        )
      end

      it "runs database migrations" do
        upgrader.upgrade
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /SKIP_POST_DEPLOYMENT_MIGRATIONS=1 bundle exec rake multisite:migrate/,
        ).ordered
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /&& bundle exec rake multisite:migrate/,
        ).ordered
      end

      it "compiles assets" do
        upgrader.upgrade
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /bundle exec rake themes:update assets:precompile/,
        )
      end

      it "logs the version upgrade" do
        expect { upgrader.upgrade }.to change {
          UserHistory.where(custom_type: "discourse_update").count
        }.by(1)
      end

      it "sets status to complete when done" do
        expect { upgrader.upgrade }.to change { upgrader.last_status }.to "complete"
      end

      it "clears the restart flag" do
        upgrader.upgrade
        expect(upgrader.web_server).to have_received(:clear_restart_flag)
      end
    end

    context "when handling branch rename from master to main" do
      before do
        allow(repo).to receive_messages(
          upstream_branch: "origin/master",
          tracking_ref: "origin/main",
        )
      end

      context "when local main branch exists" do
        before { allow(repo).to receive(:has_local_main?).and_return(true) }

        it "checks out main branch" do
          upgrader.upgrade
          expect(Open3).to have_received(:popen2e).with(a_kind_of(Hash), /git checkout main/)
        end
      end

      context "when local main branch does not exist" do
        before { allow(repo).to receive(:has_local_main?).and_return(false) }

        it "renames master to main" do
          upgrader.upgrade
          expect(Open3).to have_received(:popen2e).with(
            a_kind_of(Hash),
            /git branch -m master main/,
          )
        end
      end
    end

    context "when repo is in detached head state" do
      before { allow(repo).to receive(:detached_head?).and_return(true) }

      it "checks out the tracking ref directly" do
        upgrader.upgrade
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /git -c advice.detachedHead=false checkout/,
        )
      end
    end

    context "when there is enough memory to build alongside the web server" do
      before { allow(described_class).to receive(:available_memory).and_return(4.gigabytes) }

      it "keeps every worker running and restarts only to load the new code" do
        upgrader.upgrade
        expect(upgrader.web_server).not_to have_received(:scale_down_workers)
        expect(upgrader.web_server).to have_received(:reload).once
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /rake themes:update assets:precompile/,
        )
      end
    end

    context "when available memory cannot be read" do
      before { allow(described_class).to receive(:available_memory).and_return(nil) }

      it "frees memory before building, as before" do
        upgrader.upgrade
        expect(upgrader.web_server).to have_received(:scale_down_workers).with(2)
        expect(upgrader.web_server).to have_received(:reload).twice
      end
    end

    context "when upgrading a plugin" do
      let(:repo_path) { "#{Rails.root}/plugins/discourse-example" }

      before { allow(repo).to receive_messages(name: "discourse-example", core?: false) }

      def ran?(command)
        expect(Open3).to have_received(:popen2e).with(a_kind_of(Hash), command)
      end

      def skipped?(command)
        expect(Open3).not_to have_received(:popen2e).with(a_kind_of(Hash), command)
      end

      context "when only server code changed" do
        before do
          allow(repo).to receive(:changed_files).with("2025.12").and_return(
            %w[
              app/controllers/discourse_example/things_controller.rb
              app/views/discourse_example/things/show.html.erb
              lib/discourse_example/engine.rb
              config/routes.rb
              config/settings.yml
              config/locales/server.en.yml
              db/migrate/20261223000000_add_things.rb
              spec/requests/things_spec.rb
              README.md
            ],
          )
        end

        it "migrates and restarts without building anything" do
          upgrader.upgrade

          ran?(/git reset --hard/)
          ran?(/rake plugin:pull_compatible_all/)
          ran?(/SKIP_POST_DEPLOYMENT_MIGRATIONS=1 bundle exec rake multisite:migrate/)
          ran?(/bundle exec rake themes:update 2>&1\z/)
          ran?(/&& bundle exec rake multisite:migrate 2>&1\z/)
          skipped?(/bundle install/)
          skipped?(/pnpm install/)
          skipped?(/assets:precompile/)
          skipped?(/assets:flush_sw/)
          expect(upgrader.find_logs).to include("Only server code changed")
          expect(upgrader.last_status).to eq("complete")
        end

        it "restarts once and keeps every worker running" do
          upgrader.upgrade
          expect(upgrader.web_server).not_to have_received(:scale_down_workers)
          expect(upgrader.web_server).to have_received(:reload).once
        end

        it "settles compatible plugin versions before reading what changed" do
          upgrader.upgrade
          expect(Open3).to have_received(:popen2e).with(
            a_kind_of(Hash),
            /rake plugin:pull_compatible_all/,
          ).ordered
          expect(repo).to have_received(:changed_files).ordered
        end
      end

      {
        "a stylesheet" => "assets/stylesheets/common/things.scss",
        "admin JavaScript" => "admin/assets/javascripts/admin/routes/things.js",
        "plugin.rb" => "plugin.rb",
        "client translations" => "config/locales/client.en.yml",
        "a QUnit test" => "test/javascripts/acceptance/things-test.js",
        "package.json" => "package.json",
      }.each do |description, file|
        context "when #{description} changed" do
          before do
            allow(repo).to receive(:changed_files).and_return(["app/models/thing.rb", file])
          end

          it "builds as usual" do
            upgrader.upgrade
            ran?(/bundle install/)
            ran?(/pnpm install/)
            ran?(/rake themes:update assets:precompile/)
            ran?(/assets:flush_sw/)
          end
        end
      end

      context "when git cannot list what changed" do
        before { allow(repo).to receive(:changed_files).and_return(nil) }

        it "builds as usual" do
          upgrader.upgrade
          ran?(/rake themes:update assets:precompile/)
        end
      end

      context "when the fast path fails" do
        before do
          allow(repo).to receive(:changed_files).and_return(["app/models/thing.rb"])
          allow(Open3).to receive(:popen2e).with(
            a_kind_of(Hash),
            /SKIP_POST_DEPLOYMENT_MIGRATIONS=1/,
          ).and_raise(RuntimeError)
        end

        it "fails without scaling workers it never stopped" do
          expect {
            expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
          }.to raise_error(RuntimeError)
          expect(upgrader.last_status).to eq("failed")
          expect(upgrader.web_server).not_to have_received(:scale_up_workers)
        end
      end
    end

    context "when S3 assets are configured" do
      before do
        ENV.merge!(
          "DISCOURSE_USE_S3" => "true",
          "DISCOURSE_S3_BUCKET" => "my-bucket",
          "DISCOURSE_S3_CDN_URL" => "https://cdn.example.com",
        )
      end

      it "uploads assets to S3" do
        upgrader.upgrade
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /bundle exec rake s3:upload_assets/,
        )
      end

      it "expires missing assets from S3" do
        upgrader.upgrade
        expect(Open3).to have_received(:popen2e).with(
          a_kind_of(Hash),
          /bundle exec rake s3:expire_missing_assets/,
        )
      end
    end

    context "when an error occurs during upgrade" do
      before do
        allow(Open3).to receive(:popen2e).with(
          a_kind_of(Hash),
          /bundle install --retry 3 --jobs 4/,
        ).and_raise(RuntimeError)
      end

      it "sets status to failed" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error(RuntimeError)
        expect(upgrader.last_status).to eq("failed")
      end

      it "stops upgrading for all repos" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error(RuntimeError)
        expect(repo).to have_received(:stop_upgrading)
      end

      it "scales workers back up" do
        expect {
          expect { upgrader.upgrade }.to output(/FAILED TO UPGRADE/).to_stderr
        }.to raise_error(RuntimeError)
        expect(upgrader.web_server).to have_received(:scale_up_workers).with(2)
      end
    end
  end
end
