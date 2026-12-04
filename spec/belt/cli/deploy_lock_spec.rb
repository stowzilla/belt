# frozen_string_literal: true

require 'spec_helper'
require 'belt/cli/deploy_lock'

RSpec.describe Belt::CLI::DeployLock do
  let!(:key) { "spec-#{Process.pid}-#{rand(1_000_000)}" }

  it 'runs the block and returns its value' do
    expect(described_class.hold(key, 'waiting') { :done }).to eq(:done)
  end

  it 'makes a second holder of the same key wait for the first' do
    events = Queue.new
    reader, writer = IO.pipe

    pid = fork do
      reader.close
      described_class.hold(key, 'waiting') do
        writer.puts 'locked'
        writer.close
        sleep 0.5
      end
    end
    writer.close
    reader.gets

    expect { described_class.hold(key, 'waiting for lock') { events << :second } }
      .to output(/waiting for lock/).to_stdout
    Process.wait(pid)
    expect(events.pop).to eq(:second)
  end

  it 'does not block on a different key' do
    described_class.hold(key, 'waiting') do
      expect { described_class.hold("#{key}-other", 'waiting') { nil } }.not_to output.to_stdout
    end
  end
end
