# frozen_string_literal: true

module DockerManager
  class PitchforkAdapter < WebServerAdapter
    def server_name
      "Pitchfork"
    end

    def launcher_pid
      `pgrep -f unicorn_launcher`.strip.to_i
    end

    def master_pid
      `pgrep -f "^pitchfork monitor"`.strip.to_i
    end

    # A hot restart keeps the monitor and replaces all of its children (mold,
    # service and workers), so wait on those rather than on the monitor.
    def old_code_pids
      `pgrep -P #{master_pid}`.split("\n").map(&:to_i)
    end
  end
end
