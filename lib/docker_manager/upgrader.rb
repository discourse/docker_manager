# frozen_string_literal: true

require_relative "base_image"
require_relative "web_server_adapter"
require_relative "unicorn_adapter"
require_relative "pitchfork_adapter"

class DockerManager::Upgrader
  # Plugin paths the asset build never reads. When a plugin upgrade only
  # touches these, it needs migrations and a restart but no gems, JS packages
  # or precompile. plugin.rb is left out because it can register assets.
  RUNTIME_ONLY_PATHS = [
    %r{\Aapp/(?!assets/)},
    %r{\Alib/.+\.(rb|rake)\z},
    %r{\Aconfig/.+\.rb\z},
    %r{\Aconfig/settings\.yml\z},
    %r{\Aconfig/locales/server\.[^/]+\.yml\z},
    %r{\Adb/},
    %r{\Aspec/},
    %r{\A\.github/},
    %r{\A[^/]+\.md\z},
  ]

  # Below this, the web server is cycled and scaled down to one worker before
  # gems, JS packages and assets are built.
  MIN_AVAILABLE_MEMORY_FOR_BUILD = 2.gigabytes

  attr_reader :web_server

  delegate :min_workers, :server_name, :launcher_pid, :master_pid, :workers, to: :web_server

  def initialize(user_id, repos, from_version)
    @user_id = user_id
    @user = User.find(user_id)
    @repos = repos.is_a?(Array) ? repos : [repos]
    @from_version = from_version
    @web_server = web_server_adapter
  end

  def reset!
    @repos.each(&:stop_upgrading)
    clear_logs
    percent(0)
    status(nil)
  end

  def upgrade
    return if @repos.any? { |repo| !repo.start_upgrading }

    percent(0)
    status("running")

    clear_logs

    log("********************************************************")
    log("*** Please be patient, next steps might take a while ***")
    log("********************************************************")

    if workers.size <= min_workers
      log("ABORTING, you do not have enough #{server_name} workers running")
      raise "Not enough workers"
    end

    if launcher_pid <= 0 || master_pid <= 0
      log("ABORTING, missing #{server_name} launcher or master/monitor")
      raise "No #{server_name} master or launcher"
    end

    if DockerManager::BaseImage.outdated?
      log("ABORTING, you are running an old version of the Discourse image")
      log("Rebuild it with `./launcher rebuild app` before you update")
      raise "Base image is out of date"
    end

    percent(5)
    reloaded = false
    num_workers_spun_down = 0
    previous_commits = @repos.to_h { |repo| [repo, repo.latest_local_commit] }

    # HEAD@{upstream} is just a fancy way how to say origin/main (in normal case)
    # see http://stackoverflow.com/a/12699604/84283
    @repos.each_with_index do |repo, index|
      # We automatically handle renames from `master` -> `main`
      if repo.upstream_branch == "origin/master" && repo.tracking_ref == "origin/main"
        log "Branch has changed to #{repo.tracking_ref}"

        # Just in case `main` exists locally but is not used. Perhaps it was fetched?
        if repo.has_local_main?
          run "cd #{repo.path} && git checkout main"
        else
          run "cd #{repo.path} && git branch -m master main"
        end

        run "cd #{repo.path} && git fetch origin --tags --force"
        run "cd #{repo.path} && git branch -u origin/main main"
        run("cd #{repo.path} && git reset --hard HEAD@{upstream}")
      else
        run("cd #{repo.path} && git fetch --tags --prune-tags --prune --force")

        if repo.detached_head?
          run("cd #{repo.path} && git reset --hard")
          run("cd #{repo.path} && git -c advice.detachedHead=false checkout #{repo.tracking_ref}")
        else
          run("cd #{repo.path} && git reset --hard HEAD@{upstream}")
        end
      end

      percent(20 * (index + 1) / @repos.size)
    end

    core_upgrade = @repos.any?(&:core?)
    # Core is unchanged when only plugins are upgraded, so its gems are already
    # installed and compatible plugin versions can be settled before deciding
    # whether anything needs building.
    pull_compatible_plugins if !core_upgrade
    build_assets = core_upgrade || !runtime_only_changes?(previous_commits)

    if build_assets
      num_workers_spun_down = free_memory_for_build
      run("bundle install --retry 3 --jobs 4")
      run("if [ -f yarn.lock ]; then yarn install; else CI=1 pnpm install; fi")
      pull_compatible_plugins if core_upgrade
    end
    percent(30)
    run("SKIP_POST_DEPLOYMENT_MIGRATIONS=1 bundle exec rake multisite:migrate")
    percent(40)

    using_s3_assets =
      ENV["DISCOURSE_USE_S3"] && ENV["DISCOURSE_S3_BUCKET"] && ENV["DISCOURSE_S3_CDN_URL"]

    if build_assets
      log("*** Bundling assets. This will take a while *** ")
      run("bundle exec rake themes:update assets:precompile")
      run("bundle exec rake s3:upload_assets") if using_s3_assets
    else
      log("Only server code changed, skipping gems, JS packages and asset compilation")
      run("bundle exec rake themes:update")
    end

    percent(80)
    web_server.reload
    reloaded = true

    if build_assets
      # Flush nginx cache here - this is not critical, and the rake task may not exist yet - ignore failures here.
      percent(85)
      begin
        run("bundle exec rake assets:flush_sw")
      rescue RuntimeError
        log "WARNING: Unable to flush service worker file"
      end
    end

    percent(90)
    log("Running post deploy migrations")
    run("bundle exec rake multisite:migrate")

    run("bundle exec rake s3:expire_missing_assets") if build_assets && using_s3_assets

    log_version_upgrade
    percent(100)
    log("DONE")
    status("complete")
  rescue => ex
    status("failed")

    ["Docker Manager: FAILED TO UPGRADE", ex.inspect, ex.backtrace.join("\n")].each do |message|
      warn(message)
      log(message)
    end

    if num_workers_spun_down.to_i.positive? && !reloaded
      log "Spinning up #{num_workers_spun_down} #{server_name} worker(s) that were stopped initially"
      web_server.scale_up_workers(num_workers_spun_down)
    end

    raise ex
  ensure
    @repos.each(&:stop_upgrading)
    web_server.clear_restart_flag
  end

  def publish(type, value)
    MessageBus.publish(
      "/docker/update",
      { type: type, value: value, repos: @repos.map(&:name) },
      user_ids: [@user_id],
    )
  end

  def run(cmd)
    log "$ #{cmd}"
    msg = +""

    allowed_env = %w[
      PWD
      HOME
      SHELL
      PATH
      COMPRESS_BROTLI
      FORCE_S3_UPLOADS
      HTTP_PROXY
      HTTPS_PROXY
      NO_PROXY
      http_proxy
      https_proxy
      no_proxy
      EMBER_VERSION
    ]

    clear_env =
      Hash[
        *ENV
          .map { |k, v| [k, nil] }
          .reject { |k, v| allowed_env.include?(k) || k =~ /^DISCOURSE_/ }
          .flatten
      ]

    clear_env["RAILS_ENV"] = "production"
    clear_env["TERM"] = "dumb" # claim we have a terminal

    retval = nil
    Open3.popen2e(clear_env, "cd #{Rails.root} && #{cmd} 2>&1") do |_in, out, wait_thread|
      out.each do |line|
        line.rstrip! # the client adds newlines, so remove the one we're given
        log(line)
        msg << line << "\n"
      end
      retval = wait_thread.value
    end

    unless retval == 0
      STDERR.puts("FAILED: '#{cmd}' exited with a return value of #{retval}")
      STDERR.puts(msg)
      raise RuntimeError
    end
  end

  def logs_key
    "logs:#{@repos.map(&:path).join(", ")}:#{@from_version}"
  end

  def clear_logs
    Discourse.redis.del(logs_key)
  end

  def find_logs
    Discourse.redis.get(logs_key)
  end

  def percent_key
    "percent:#{@repos.map(&:path).join(", ")}:#{@from_version}"
  end

  def last_percentage
    Discourse.redis.get(percent_key)
  end

  def percent(val)
    Discourse.redis.set(percent_key, val)
    Discourse.redis.expire(percent_key, 30.minutes)
    publish("percent", val)
  end

  def log(message)
    Discourse.redis.append(logs_key, message + "\n")
    Discourse.redis.expire(logs_key, 30.minutes)
    publish("log", message)
  end

  def status_key
    "status:#{@repos.map(&:path).join(", ")}:#{@from_version}"
  end

  def last_status
    Discourse.redis.get(status_key)
  end

  def status(val)
    Discourse.redis.set(status_key, val)
    Discourse.redis.expire(status_key, 30.minutes)
    publish("status", val)
  end

  def log_version_upgrade
    # Using cached user object to minimize database access after running migrations
    StaffActionLogger.new(@user).log_custom(
      "discourse_update",
      from_version: @from_version,
      repository: @repos.map(&:path).join(", "),
    )
  end

  def self.available_memory
    kilobytes = File.read("/proc/meminfo")[/^MemAvailable:\s+(\d+) kB/, 1]
    kilobytes.to_i.kilobytes if kilobytes
  rescue Errno::ENOENT
    nil
  end

  private

  def pull_compatible_plugins
    run("LOAD_PLUGINS=0 bundle exec rake plugin:pull_compatible_all")
  rescue RuntimeError
    log "Unable checkout compatible plugin versions"
  end

  def runtime_only_changes?(previous_commits)
    @repos.all? do |repo|
      files = repo.changed_files(previous_commits[repo])
      files && files.all? { |file| RUNTIME_ONLY_PATHS.any? { |pattern| pattern.match?(file) } }
    end
  end

  # Returns how many workers were stopped, so a failed upgrade can restore them.
  def free_memory_for_build
    available = self.class.available_memory
    if available && available >= MIN_AVAILABLE_MEMORY_FOR_BUILD
      log("#{available / 1.megabyte} MB of memory available, keeping #{server_name} running")
      return 0
    end

    log("Cycling #{server_name}, to free up memory")
    web_server.reload

    count = workers.size - min_workers
    if count.positive?
      log "Stopping #{count} #{server_name} worker(s), to free up memory"
      web_server.scale_down_workers(count)
    end
    count
  end

  def web_server_adapter
    if `pgrep -f '^unicorn[^_]'`.present?
      DockerManager::UnicornAdapter
    else
      DockerManager::PitchforkAdapter
    end.new(self)
  end
end
