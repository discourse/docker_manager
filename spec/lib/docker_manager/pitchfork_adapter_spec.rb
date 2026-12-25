# frozen_string_literal: true

require "docker_manager/upgrader"

RSpec.describe DockerManager::PitchforkAdapter do
  subject(:adapter) { described_class.new(upgrader) }

  let(:upgrader) { instance_double(DockerManager::Upgrader, log: nil) }

  before { allow_any_instance_of(Kernel).to receive(:`) }

  it_behaves_like "a web server adapter"

  describe "#server_name" do
    it "returns 'Pitchfork'" do
      expect(adapter.server_name).to eq("Pitchfork")
    end
  end

  describe "#launcher_pid" do
    before do
      allow_any_instance_of(Kernel).to receive(:`).with("pgrep -f unicorn_launcher").and_return(
        "1234\n",
      )
    end

    it "returns the pid of the 'unicorn_launcher' process" do
      expect(adapter.launcher_pid).to eq(1234)
    end
  end

  describe "#master_pid" do
    before do
      allow_any_instance_of(Kernel).to receive(:`).with('pgrep -f "^pitchfork monitor"').and_return(
        "5678\n",
      )
    end

    it "returns the pid of the Pitchfork monitor process" do
      expect(adapter.master_pid).to eq(5678)
    end
  end

  describe "#old_code_pids" do
    before do
      allow_any_instance_of(Kernel).to receive(:`).with('pgrep -f "^pitchfork monitor"').and_return(
        "5678\n",
      )
      allow_any_instance_of(Kernel).to receive(:`).with("pgrep -P 5678").and_return(
        "5680\n5690\n5701\n5702\n",
      )
    end

    it "returns the monitor's children, which a hot restart replaces" do
      expect(adapter.old_code_pids).to eq([5680, 5690, 5701, 5702])
    end
  end
end
